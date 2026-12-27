-- Runs once, when the database is empty.
CREATE TABLE users (
  id int NOT NULL AUTO_INCREMENT,
  email varchar(255) NOT NULL,
  username varchar(50) DEFAULT NULL,
  passwordHash text NOT NULL,
  passwordSalt text NOT NULL,
  authToken text DEFAULT NULL,
  PRIMARY KEY (id),
  UNIQUE KEY email (email)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

CREATE TABLE expenses (
  id int NOT NULL AUTO_INCREMENT,
  user_id int NOT NULL,
  amount decimal(10,2) NOT NULL,
  description text DEFAULT NULL,
  categories text DEFAULT NULL,
  date date NOT NULL,
  PRIMARY KEY (id),
  FOREIGN KEY (user_id) REFERENCES users (id)
) DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
