-- Local practice rewards. Apply after the Servicebot and Noelia fixtures.
START TRANSACTION;
INSERT INTO creature_kill_xp (template_id, amount) VALUES (50868,70)
ON DUPLICATE KEY UPDATE template_id=template_id;
INSERT INTO quest_reward_xp (quest_id, amount) VALUES (10045,100),(10108,100)
ON DUPLICATE KEY UPDATE quest_id=quest_id;
COMMIT;
