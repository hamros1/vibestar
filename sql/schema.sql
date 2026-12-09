CREATE TABLE IF NOT EXISTS player_accounts (
    id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    login VARBINARY(1024) NOT NULL UNIQUE,
    srp_salt BINARY(16) NOT NULL,
    srp_verifier BINARY(128) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS realm_tickets (
    owner VARBINARY(1024) PRIMARY KEY,
    account_id INT UNSIGNED NOT NULL,
    realm SMALLINT UNSIGNED NOT NULL,
    key_hash BINARY(32) NOT NULL,
    expires_at DATETIME(6) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_rosters (
    realm SMALLINT UNSIGNED NOT NULL,
    owner VARBINARY(1024) NOT NULL,
    PRIMARY KEY (realm, owner)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS characters (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    realm SMALLINT UNSIGNED NOT NULL,
    owner VARBINARY(1024) NOT NULL,
    name VARCHAR(60) CHARACTER SET utf8mb4 NOT NULL,
    name_key VARBINARY(240) NOT NULL,
    creation_id INT UNSIGNED NOT NULL,
    race INT UNSIGNED NOT NULL,
    sex INT UNSIGNED NOT NULL,
    class INT UNSIGNED NOT NULL,
    faction INT UNSIGNED NOT NULL,
    path INT UNSIGNED NOT NULL,
    look_ids BLOB NOT NULL,
    look_values BLOB NOT NULL,
    bones BLOB NOT NULL,
    UNIQUE KEY realm_name (realm, name_key),
    FOREIGN KEY (realm, owner) REFERENCES character_rosters (realm, owner)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_locations (
    character_id BIGINT UNSIGNED PRIMARY KEY,
    world SMALLINT UNSIGNED NOT NULL,
    zone SMALLINT UNSIGNED NOT NULL,
    x DOUBLE NOT NULL,
    y DOUBLE NOT NULL,
    z DOUBLE NOT NULL,
    yaw DOUBLE NOT NULL,
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_deaths (
    character_id BIGINT UNSIGNED PRIMARY KEY,
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS creature_template (
    id INT UNSIGNED PRIMARY KEY,
    creature_id INT UNSIGNED NOT NULL CHECK (creature_id BETWEEN 1 AND 262143),
    display_id INT UNSIGNED NOT NULL CHECK (display_id BETWEEN 1 AND 131071),
    faction SMALLINT UNSIGNED NOT NULL CHECK (faction < 16384),
    level SMALLINT UNSIGNED NOT NULL CHECK (level > 0),
    health INT UNSIGNED NOT NULL CHECK (health > 0)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS creature_spawn (
    id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    template_id INT UNSIGNED NOT NULL,
    realm SMALLINT UNSIGNED NOT NULL,
    world SMALLINT UNSIGNED NOT NULL CHECK (world BETWEEN 1 AND 32767),
    zone SMALLINT UNSIGNED NOT NULL CHECK (zone < 32768),
    x DOUBLE NOT NULL,
    y DOUBLE NOT NULL,
    z DOUBLE NOT NULL,
    yaw DOUBLE NOT NULL,
    KEY realm_world (realm, world),
    FOREIGN KEY (template_id) REFERENCES creature_template(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS creature_spawn_wander (
    spawn_id INT UNSIGNED PRIMARY KEY,
    radius DECIMAL(6,2) UNSIGNED NOT NULL CHECK (radius > 0),
    FOREIGN KEY (spawn_id) REFERENCES creature_spawn(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS creature_training_target (
    template_id INT UNSIGNED PRIMARY KEY,
    FOREIGN KEY (template_id) REFERENCES creature_template(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS creature_melee (
    template_id INT UNSIGNED PRIMARY KEY,
    damage SMALLINT UNSIGNED NOT NULL CHECK (damage > 0),
    FOREIGN KEY (template_id) REFERENCES creature_template(id) ON DELETE CASCADE
) ENGINE=InnoDB;
