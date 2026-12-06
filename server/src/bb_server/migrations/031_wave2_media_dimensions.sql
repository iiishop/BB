ALTER TABLE media ADD COLUMN width INTEGER
 CHECK(width IS NULL OR (kind='image' AND typeof(width)='integer' AND width>0));
ALTER TABLE media ADD COLUMN height INTEGER
 CHECK((width IS NULL AND height IS NULL) OR (width IS NOT NULL AND typeof(height)='integer' AND height>0));
