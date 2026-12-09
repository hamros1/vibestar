-- Noelia gives and receives both faction variants of Cryo Awakening Protocol.
-- This realm also counts Sabotaged Servicebots toward the ten Holobot kills.
START TRANSACTION;
INSERT INTO creature_template (id,creature_id,display_id,faction,level,health)
VALUES (47431,47431,23388,219,1,1000)
ON DUPLICATE KEY UPDATE id=id;
INSERT INTO creature_spawn (id,template_id,realm,world,zone,x,y,z,yaw)
VALUES (4,47431,1,3460,5966,150.397,-881.608,-421.391,0)
ON DUPLICATE KEY UPDATE id=id;
INSERT INTO quest_template (id,faction,giver_creature,target_creature,alternate_target,required_kills,reward_item,reward_stack_limit)
VALUES (10045,167,47431,47436,39994,10,8115,100),
       (10108,166,47431,47436,39994,10,8115,100)
ON DUPLICATE KEY UPDATE id=id;
COMMIT;
