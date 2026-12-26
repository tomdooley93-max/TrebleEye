-- Körs när sidan som läser genom svanen_read är live: ingen läser svanen_state direkt längre.
revoke select on public.svanen_state from anon, authenticated;
