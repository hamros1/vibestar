-- Optional shield for testing Emergency Reserves and Triage. Apply after the Servicebot fixture.
INSERT INTO creature_loot_template (template_id,item_id,stack_limit,quality)
VALUES (50868,9635,1,4)
ON DUPLICATE KEY UPDATE template_id=template_id;
