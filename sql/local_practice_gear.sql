-- Apply after local_practice_bot.sql. Build 16042 Item2 88041, Remarkable Stalker's Exanweave Augment.
INSERT INTO creature_loot_template (template_id,item_id,stack_limit,quality)
VALUES (50868,88041,1,5)
ON DUPLICATE KEY UPDATE template_id=template_id;
