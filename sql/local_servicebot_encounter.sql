-- Local encounter east of the Target Dummy. Apply after local_practice_bot.sql.
-- Build 16042 Faction2Relationship row 746 marks 233 hostile to parent 165
-- of both player factions (166 and 167). Placement and radius are local tuning.
START TRANSACTION;
INSERT INTO creature_spawn (id,template_id,realm,world,zone,x,y,z,yaw)
VALUES (59665,50868,1,3460,5966,169.397,-881.608,-417.391,1.5708)
ON DUPLICATE KEY UPDATE id=id;
INSERT INTO creature_spawn_aggro (spawn_id,player_faction,radius)
SELECT s.id,f.id,8 FROM creature_spawn s CROSS JOIN (SELECT 166 AS id UNION ALL SELECT 167) f
WHERE s.id=59665 AND s.template_id=50868 AND s.realm=1
ON DUPLICATE KEY UPDATE radius=creature_spawn_aggro.radius;
COMMIT;
