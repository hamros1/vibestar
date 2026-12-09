-- A reactive sparring partner a few steps from the stationary Target Dummy.
START TRANSACTION;
-- Client creature 39994 is the Sabotaged Servicebot. The original 50868 is a scenery prop.
INSERT INTO creature_template (id, creature_id, display_id, faction, level, health)
VALUES (50868, 39994, 21322, 233, 1, 150)
ON DUPLICATE KEY UPDATE creature_id=IF(creature_id=50868, 39994, creature_id);
INSERT INTO creature_melee (template_id, damage) VALUES (50868, 25)
ON DUPLICATE KEY UPDATE template_id=template_id;
-- Build 16042 Item2: Broken Gears, inferior quality, stacks of 100.
INSERT INTO creature_loot_template (template_id, item_id, stack_limit, quality) VALUES (50868, 8115, 100, 1)
ON DUPLICATE KEY UPDATE template_id=template_id;
INSERT INTO creature_spawn (id, template_id, realm, world, zone, x, y, z, yaw)
VALUES (3, 50868, 1, 3460, 5966, 141.397, -881.608, -417.391, -1.5708)
ON DUPLICATE KEY UPDATE id=id;
COMMIT;
