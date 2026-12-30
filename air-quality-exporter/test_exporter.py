import asyncio
import exporter as e
from unittest.mock import AsyncMock, patch
from prometheus_client import REGISTRY

def cap(i, asset): return {"interfaceName": "Alexa.RangeController", "instance": i, "resources": {"friendlyNames": [{"value": {"assetId": asset}}]}}
T = "2026-12-30T12:00:00.000Z"
app = {"entityId": "x", "friendlyName": "Room", "applianceTypes": ["AIR_QUALITY_MONITOR"],
       "capabilities": [cap("4", "Alexa.AirQuality.Humidity"), cap("6", "Alexa.AirQuality.ParticulateMatter"), {"interfaceName": "Alexa"}]}
states = {"x": [
    {"namespace": "Alexa.TemperatureSensor", "value": {"value": 68, "scale": "FAHRENHEIT"}, "timeOfSample": T},
    {"namespace": "Alexa.RangeController", "instance": "4", "value": 41.0, "timeOfSample": T},
    {"namespace": "Alexa.RangeController", "instance": "99", "value": 7}]}
g = lambda n: REGISTRY.get_sample_value(n, {"monitor": "Room"})
def run(s):
    with patch.object(e.AlexaAPI, "get_devices_gql", AsyncMock(return_value=[{"id": "ep", "legacyAppliance": app}, {"legacyAppliance": None}])), \
         patch.object(e.AlexaAPI, "get_entity_state_gql", AsyncMock(return_value=s)):
        asyncio.run(e.poll(None))
run(states)
assert abs(g("air_quality_temperature_celsius") - 20) < 1e-9
assert g("air_quality_humidity_percent") == 41 and g("air_quality_sample_timestamp_seconds") == 1798632000
try: run({}); raise SystemExit("expected failure")
except RuntimeError: pass
assert g("air_quality_humidity_percent") is None
print("ok")
