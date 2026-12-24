-- Only the current attempt of a sending delivery may be open.
-- Historical completion times are unknown. Leave these rows untouched.
SELECT d.status, count(*) AS unfinished_attempts
FROM webhook_attempt a
JOIN webhook_delivery d ON d.id = a.delivery_id
WHERE a.completed_at IS NULL
  AND (d.status <> 'sending' OR a.attempt <> d.attempts)
GROUP BY d.status
ORDER BY d.status;
