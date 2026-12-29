# Isolated local Supabase

This profile boots a local database from a schema-only snapshot of the hosted
`public` schema. It keeps the incomplete legacy migration chain in the main
`supabase/migrations` directory out of the local startup path and does not copy
hosted table rows.

Refresh the snapshot from the linked hosted project, then start and inspect the
local stack from the repository root:

```sh
supabase db dump --remote --schema public --file local-supabase/supabase/seed.sql
supabase start --workdir local-supabase
supabase status --workdir local-supabase
```

Stop the isolated stack with:

```sh
supabase stop --workdir local-supabase
```

The snapshot is for local development only; do not use it as a production
migration or push it to the hosted project.
