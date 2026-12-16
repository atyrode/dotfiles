-- Run on WSL only. One sample; compare packet counts only across fresh, same-boot observations.
WITH observation AS (
  SELECT CAST(strftime('%s', 'now') AS INTEGER) AS sampled, total_seconds AS up FROM uptime
), last_call AS (
  SELECT count(*) AS entries, min(mtime) AS completed,
         CASE WHEN uid = 0 AND type = 'regular' AND size = 0 AND symlink = 0
              AND substr(filename, 1, instr(filename, '-') - 1) IN ('find', 'list', 'mint', 'delete', 'drain')
              AND substr(filename, instr(filename, '-') + 1) IN ('answered', 'unreachable', 'failed')
              THEN filename END AS stage
  FROM file WHERE directory = '/var/lib/myparcelle-ci-wsl/control/registrar-status'
)
SELECT sampled AS observed_utc, up AS uptime_seconds, ipackets AS received, opackets AS sent,
       CASE WHEN entries = 1 AND stage IS NOT NULL AND completed BETWEEN sampled - up AND sampled
            THEN completed END AS last_call_utc,
       CASE WHEN entries = 1 AND completed BETWEEN sampled - min(up, 300) AND sampled
            THEN coalesce(stage, 'unknown') ELSE 'unknown' END AS registrar
FROM observation CROSS JOIN last_call
LEFT JOIN interface_details ON interface = 'fleet';
