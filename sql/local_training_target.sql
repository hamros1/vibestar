-- Level-one practice target using the build-16042 Target Dummy model and Bot Aggressive faction.
START TRANSACTION;
INSERT INTO creature_template (id, creature_id, display_id, faction, level, health)
VALUES (75108, 75108, 23017, 233, 1, 200)
ON DUPLICATE KEY UPDATE id=id;
INSERT INTO creature_training_target (template_id) VALUES (75108)
ON DUPLICATE KEY UPDATE template_id=template_id;
INSERT INTO creature_spawn (id, template_id, realm, world, zone, x, y, z, yaw)
VALUES (2, 75108, 1, 3460, 5966, 145.39694, -881.60797, -417.39142, -1.5708)
ON DUPLICATE KEY UPDATE id=id;
COMMIT;
