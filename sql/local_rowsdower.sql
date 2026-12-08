-- Optional local realm fixture. Creature2 and Creature2DisplayInfo IDs are for build 16042.
START TRANSACTION;
INSERT INTO creature_template (id, creature_id, display_id, faction, level, health)
VALUES (27379, 27379, 21619, 368, 1, 100)
ON DUPLICATE KEY UPDATE id=id;
INSERT INTO creature_spawn (id, template_id, realm, world, zone, x, y, z, yaw)
VALUES (1, 27379, 1, 3460, 5966, 149.39694, -881.60797, -417.39142, -1.5707963)
ON DUPLICATE KEY UPDATE id=id;
INSERT INTO creature_spawn_wander (spawn_id, radius)
SELECT id, 5 FROM creature_spawn WHERE id=1 AND template_id=27379 AND realm=1
ON DUPLICATE KEY UPDATE radius=creature_spawn_wander.radius;
COMMIT;
