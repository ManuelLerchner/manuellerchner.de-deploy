"""Prometheus exporter for Amazon Smart Air Quality Monitors.

    exporter.py login   sign in to Amazon once, through a local proxy
    exporter.py         serve the metrics
"""

import asyncio
import json
import logging
import os
import sys
import time
from datetime import datetime
from pathlib import Path

from alexapy import AlexaAPI, AlexaLogin, AlexaProxy
from prometheus_client import (
    GC_COLLECTOR,
    PLATFORM_COLLECTOR,
    PROCESS_COLLECTOR,
    REGISTRY,
    Gauge,
    start_http_server,
)

DATA_DIR = Path(os.environ.get("DATA_DIR", "/data"))
AMAZON_DOMAIN = os.environ.get("AMAZON_DOMAIN", "amazon.de")
POLL_SECONDS = int(os.environ.get("POLL_SECONDS", "300"))
METRICS_PORT = int(os.environ.get("METRICS_PORT", "9120"))
LOGIN_PORT = int(os.environ.get("LOGIN_PORT", "8099"))
POLL_TIMEOUT_SECONDS = 120

ACCOUNT_FILE = DATA_DIR / "account.json"
OAUTH_FIELDS = ("access_token", "refresh_token", "mac_dms", "expires_in")

log = logging.getLogger("air-quality")

UP = Gauge("air_quality_up", "Whether the last request to Amazon returned readings")
LAST_SUCCESS = Gauge(
    "air_quality_last_success_timestamp_seconds", "Time of the last successful request"
)
SAMPLE_TIME = Gauge(
    "air_quality_sample_timestamp_seconds",
    "Time of the newest reading, as reported by Amazon",
    ["monitor"],
)
TEMPERATURE = Gauge("air_quality_temperature_celsius", "Temperature", ["monitor"])
SENSORS = {
    "Alexa.AirQuality.Humidity": Gauge(
        "air_quality_humidity_percent", "Relative humidity", ["monitor"]
    ),
    "Alexa.AirQuality.ParticulateMatter": Gauge(
        "air_quality_pm25_micrograms_per_cubic_meter", "PM2.5", ["monitor"]
    ),
    "Alexa.AirQuality.VolatileOrganicCompounds": Gauge(
        "air_quality_voc_index", "Volatile organic compounds, no unit", ["monitor"]
    ),
    "Alexa.AirQuality.CarbonMonoxide": Gauge(
        "air_quality_carbon_monoxide_ppm", "Carbon monoxide", ["monitor"]
    ),
    "Alexa.AirQuality.IndoorAirQuality": Gauge(
        "air_quality_score", "Amazon's score from 0 (bad) to 100 (good)", ["monitor"]
    ),
}
READINGS = [SAMPLE_TIME, TEMPERATURE, *SENSORS.values()]


def data_path(name: str) -> str:
    path = DATA_DIR / name
    path.parent.mkdir(parents=True, exist_ok=True)
    return str(path)


def create_login(account: dict) -> AlexaLogin:
    login = AlexaLogin(
        url=account["domain"],
        email=account["email"],
        password="",  # typed on Amazon's own page, never stored
        outputpath=data_path,
        oauth=account.get("oauth"),
        uuid=account.get("uuid"),
        app_name="Air Quality Exporter",
    )
    login.customer_id = account.get("customer_id")
    return login


def save_account(login: AlexaLogin) -> None:
    account = {
        "domain": login.url,
        "email": login.email,
        "uuid": login.uuid,
        "customer_id": login.customer_id,
        "oauth": {field: getattr(login, field) for field in OAUTH_FIELDS},
    }
    temporary = ACCOUNT_FILE.with_suffix(".tmp")
    temporary.unlink(missing_ok=True)
    with open(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        json.dump(account, f)
    temporary.replace(ACCOUNT_FILE)


async def sign_in() -> None:
    email = input("Email of the Amazon account: ").strip()
    login = create_login({"domain": AMAZON_DOMAIN, "email": email})
    proxy = AlexaProxy(login, f"http://localhost:{LOGIN_PORT}")
    await proxy.start_proxy(host="0.0.0.0")
    print(f"Open http://localhost:{LOGIN_PORT} and sign in. Waiting ...", flush=True)
    try:
        while not (login.authorization_code or login.access_token):
            await asyncio.sleep(1)
        await asyncio.sleep(2)  # let the browser receive the last page
        if not await login.test_loggedin() or not login.refresh_token:
            sys.exit("Amazon did not accept the login. Is the email the one you signed in with?")
        save_account(login)
        print("Signed in.")
    finally:
        await proxy.runner.cleanup()
        await login.close()


def is_monitor(endpoint: dict) -> bool:
    appliance = endpoint.get("legacyAppliance") or {}
    return "AIR_QUALITY_MONITOR" in (appliance.get("applianceTypes") or [])


def sensor_instances(appliance: dict) -> dict[str, Gauge]:
    """Map instance numbers to metrics. The numbers can differ between monitors."""
    instances = {}
    for capability in appliance.get("capabilities") or []:
        resources = capability.get("resources") or {}
        for name in resources.get("friendlyNames") or []:
            asset = (name.get("value") or {}).get("assetId")
            if asset in SENSORS:
                instances[str(capability.get("instance"))] = SENSORS[asset]
    return instances


def to_celsius(temperature: dict) -> float:
    value = float(temperature["value"])
    return (value - 32) / 1.8 if temperature.get("scale") == "FAHRENHEIT" else value


def record(appliance: dict, states: list[dict]) -> int:
    """Update the metrics of one monitor and return the number of readings."""
    monitor = appliance.get("friendlyName") or appliance["entityId"]
    instances = sensor_instances(appliance)
    sample_times = []
    count = 0
    for state in states:
        if state["namespace"] == "Alexa.TemperatureSensor":
            TEMPERATURE.labels(monitor).set(to_celsius(state["value"]))
        elif state["namespace"] == "Alexa.RangeController" and state.get("instance") in instances:
            instances[state["instance"]].labels(monitor).set(float(state["value"]))
        else:
            continue
        count += 1
        if sampled := state.get("timeOfSample"):
            sample_times.append(datetime.fromisoformat(sampled).timestamp())
    if sample_times:
        SAMPLE_TIME.labels(monitor).set(max(sample_times))
    return count


async def poll(login: AlexaLogin) -> None:
    endpoints = await AlexaAPI.get_devices_gql(login)
    if endpoints is None:
        raise RuntimeError("Amazon returned no device list")
    monitors = [endpoint for endpoint in endpoints if is_monitor(endpoint)]
    if not monitors:
        raise RuntimeError(f"no air quality monitor among {len(endpoints)} devices")

    entity_ids = [monitor["legacyAppliance"]["entityId"] for monitor in monitors]
    states = await AlexaAPI.get_entity_state_gql(login, entity_ids, endpoints=monitors)
    # An offline monitor must leave a gap instead of repeating its last value.
    for gauge in READINGS:
        gauge.clear()
    count = sum(
        record(monitor["legacyAppliance"], (states or {}).get(entity_id, []))
        for monitor, entity_id in zip(monitors, entity_ids)
    )
    if not count:
        raise RuntimeError("Amazon returned no readings")
    log.info("%d readings from %d monitor(s)", count, len(monitors))


async def serve() -> None:
    if not ACCOUNT_FILE.exists():
        sys.exit("Not signed in: run the 'login' command first")
    login = create_login(json.loads(ACCOUNT_FILE.read_text()))
    for collector in (GC_COLLECTOR, PLATFORM_COLLECTOR, PROCESS_COLLECTOR):
        REGISTRY.unregister(collector)
    start_http_server(METRICS_PORT)

    cookies = await login.load_cookie()
    signed_in = False
    while True:
        try:
            async with asyncio.timeout(POLL_TIMEOUT_SECONDS):
                if not signed_in:
                    if not await login.test_loggedin(cookies or None):
                        raise RuntimeError("Amazon rejected the saved login")
                    cookies = None
                    save_account(login)
                    signed_in = True
                await poll(login)
            UP.set(1)
            LAST_SUCCESS.set(time.time())
        except Exception as error:  # any failure must end in a retry, not a crash loop
            log.error("%s: %s", type(error).__name__, error)
            signed_in = False
            UP.set(0)
            for gauge in READINGS:
                gauge.clear()
        await asyncio.sleep(POLL_SECONDS)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    logging.getLogger("alexapy").setLevel(logging.WARNING)
    for name in ("httpx", "aiohttp.access"):  # they log login URLs
        logging.getLogger(name).setLevel(logging.WARNING)
    asyncio.run(sign_in() if sys.argv[1:] == ["login"] else serve())
