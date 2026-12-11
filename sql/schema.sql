CREATE TABLE IF NOT EXISTS player_accounts (
    id INT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    login VARBINARY(1024) NOT NULL UNIQUE,
    srp_salt BINARY(16) NOT NULL,
    srp_verifier BINARY(128) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS account_gm (
    account_id INT UNSIGNED PRIMARY KEY,
    FOREIGN KEY (account_id) REFERENCES player_accounts(id) ON DELETE CASCADE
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

CREATE TABLE IF NOT EXISTS practice_instance (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    character_id BIGINT UNSIGNED NOT NULL UNIQUE,
    worker VARBINARY(60) NOT NULL,
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- Absence selects the public copy, including characters saved before instance routing.
CREATE TABLE IF NOT EXISTS character_private_instance (
    character_id BIGINT UNSIGNED PRIMARY KEY,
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

-- Detection is opt-in per spawn and player faction. Reactive creatures have no rows.
CREATE TABLE IF NOT EXISTS creature_spawn_aggro (
    spawn_id INT UNSIGNED NOT NULL,
    player_faction SMALLINT UNSIGNED NOT NULL,
    radius DECIMAL(6,2) UNSIGNED NOT NULL CHECK (radius > 0),
    PRIMARY KEY (spawn_id, player_faction),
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

CREATE TABLE IF NOT EXISTS creature_loot_template (
    template_id INT UNSIGNED NOT NULL,
    item_id INT UNSIGNED NOT NULL CHECK (item_id BETWEEN 1 AND 262143),
    stack_limit INT UNSIGNED NOT NULL CHECK (stack_limit > 0),
    quality INT UNSIGNED NOT NULL,
    PRIMARY KEY (template_id,item_id),
    FOREIGN KEY (template_id) REFERENCES creature_template(id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- Lower GUIDs are reserved for the client's starter equipment and ability items.
CREATE TABLE IF NOT EXISTS character_inventory (
    guid BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    character_id BIGINT UNSIGNED NOT NULL,
    bag_slot TINYINT UNSIGNED NOT NULL CHECK (bag_slot < 16),
    item_id INT UNSIGNED NOT NULL CHECK (item_id BETWEEN 1 AND 262143),
    stack_count INT UNSIGNED NOT NULL CHECK (stack_count > 0),
    location TINYINT UNSIGNED NOT NULL DEFAULT 1 CHECK (location IN (0,1)),
    UNIQUE KEY character_slot (character_id, location, bag_slot),
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB AUTO_INCREMENT=8589934592;

-- Existing inventories use location 1 (bags). Both schema upgrades are atomic DDL.
SET @inventory_upgrade = IF(EXISTS (SELECT 1 FROM information_schema.columns
    WHERE table_schema=DATABASE() AND table_name='character_inventory' AND column_name='location'),
    'DO 0', 'ALTER TABLE character_inventory ADD location TINYINT UNSIGNED NOT NULL DEFAULT 1 CHECK (location IN (0,1)),
    DROP INDEX character_slot, ADD UNIQUE KEY character_slot (character_id,location,bag_slot)');
PREPARE upgrade FROM @inventory_upgrade;
EXECUTE upgrade;
DEALLOCATE PREPARE upgrade;

SET @loot_upgrade = IF(EXISTS (SELECT 1 FROM information_schema.statistics
    WHERE table_schema=DATABASE() AND table_name='creature_loot_template' AND index_name='PRIMARY' AND column_name='item_id'),
    'DO 0', 'ALTER TABLE creature_loot_template DROP PRIMARY KEY, ADD PRIMARY KEY (template_id,item_id)');
PREPARE upgrade FROM @loot_upgrade;
EXECUTE upgrade;
DEALLOCATE PREPARE upgrade;

-- Legacy item-linked claims, retained for the receipt migration below.
CREATE TABLE IF NOT EXISTS character_loot_claim (
    claim_key BINARY(16) PRIMARY KEY,
    item_guid BIGINT UNSIGNED NOT NULL,
    FOREIGN KEY (item_guid) REFERENCES character_inventory(guid) ON DELETE CASCADE
) ENGINE=InnoDB;

-- Receipts belong to the character, including after a claimed stack is removed.
CREATE TABLE IF NOT EXISTS character_loot_receipt (
    claim_key BINARY(16) PRIMARY KEY,
    character_id BIGINT UNSIGNED NOT NULL,
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- Preserve claims from installations which recorded the awarded item GUID.
INSERT IGNORE INTO character_loot_receipt (claim_key,character_id)
    SELECT c.claim_key,i.character_id FROM character_loot_claim c
    JOIN character_inventory i ON i.guid=c.item_guid;

-- Single-objective kill quests for the local realm.
CREATE TABLE IF NOT EXISTS quest_template (
    id SMALLINT UNSIGNED PRIMARY KEY CHECK (id BETWEEN 1 AND 32767),
    faction SMALLINT UNSIGNED NOT NULL,
    giver_creature INT UNSIGNED NOT NULL,
    target_creature INT UNSIGNED NOT NULL,
    alternate_target INT UNSIGNED NOT NULL DEFAULT 0,
    required_kills INT UNSIGNED NOT NULL CHECK (required_kills > 0),
    reward_item INT UNSIGNED NOT NULL CHECK (reward_item BETWEEN 1 AND 262143),
    reward_stack_limit INT UNSIGNED NOT NULL CHECK (reward_stack_limit > 0)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_quest (
    character_id BIGINT UNSIGNED NOT NULL,
    quest_id SMALLINT UNSIGNED NOT NULL,
    progress INT UNSIGNED NOT NULL DEFAULT 0,
    tracked BOOLEAN NOT NULL DEFAULT TRUE,
    rewarded BOOLEAN NOT NULL DEFAULT FALSE,
    PRIMARY KEY (character_id, quest_id),
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE,
    FOREIGN KEY (quest_id) REFERENCES quest_template(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_quest_credit (
    character_id BIGINT UNSIGNED NOT NULL,
    quest_id SMALLINT UNSIGNED NOT NULL,
    kill_key BINARY(16) NOT NULL,
    PRIMARY KEY (character_id, quest_id, kill_key),
    FOREIGN KEY (character_id, quest_id) REFERENCES character_quest(character_id, quest_id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_experience (
    character_id BIGINT UNSIGNED PRIMARY KEY,
    total_xp INT UNSIGNED NOT NULL DEFAULT 0,
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS character_kill_xp_receipt (
    character_id BIGINT UNSIGNED NOT NULL,
    kill_key BINARY(16) NOT NULL,
    PRIMARY KEY (character_id,kill_key),
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS creature_kill_xp (
    template_id INT UNSIGNED PRIMARY KEY,
    amount INT UNSIGNED NOT NULL,
    FOREIGN KEY (template_id) REFERENCES creature_template(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS quest_reward_xp (
    quest_id SMALLINT UNSIGNED PRIMARY KEY,
    amount INT UNSIGNED NOT NULL,
    FOREIGN KEY (quest_id) REFERENCES quest_template(id) ON DELETE CASCADE
) ENGINE=InnoDB;

-- Eight little-endian Spell4Base IDs for the primary class action set; zero is empty.
CREATE TABLE IF NOT EXISTS character_action_set (
    character_id BIGINT UNSIGNED PRIMARY KEY,
    slots BINARY(32) NOT NULL,
    FOREIGN KEY (character_id) REFERENCES characters(id) ON DELETE CASCADE
) ENGINE=InnoDB;
