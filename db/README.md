# Database

`@pik-market-watch/db` owns the PostgreSQL schema and persistence. `src/client.js` provides connections and leases, `src/ingestion.js` writes listing/search state, `src/raw-responses.js` manages archives and retention, and `src/migrate.js` applies schema changes.

Run from the repository root after `npm ci`:

```sh
npm test --workspace @pik-market-watch/db
npm run test:integration
npm run migrate --workspace @pik-market-watch/db
npm run maintenance --workspace @pik-market-watch/db
```

Integration tests use disposable databases. Migration and maintenance jobs require `DATABASE_URL` with the appropriate role. Settings live in `src/config.js`.

`init-lean/` supplies both first-boot initialization and later migrations. Listing data lives in `lean`; extensions and the migration ledger live in `public`. Create the external `POSTGRES_VOLUME_NAME` volume before startup (default `olx-price-ext_pgdata_pg18`, kept from the project's earlier name so existing data stays attached).

The numbered SQL files run in lexical order:

| File                            | Responsibility                                                                                                    |
| ------------------------------- | ----------------------------------------------------------------------------------------------------------------- |
| `00-extensions.sql`             | Required PostGIS and statistics extensions                                                                        |
| `01-baseline-schema.sql`        | Complete schema, including daily prices and lifecycle events, raw archives, page manifests, and dashboard indexes |
| `02-baseline-neighborhoods.sql` | Neighborhood boundaries                                                                                           |
| `zz-database-roles.sh`          | Runtime, migration, reporting, Superset metadata and backup roles                                                 |

The `00`–`02` baseline creates the current schema directly. It replaced migrations `01-lean-schema.sql` through `10-html-attribute-placeholders.sql` on 2026-10-13. A database whose ledger records all of those files has its ledger rows replaced by the baseline files. One that recorded only some of them is rejected and must first run commit `5ae7d28`.

The migrator records checksums in `public.schema_migrations` and rejects changed files. When Docker has already initialized a database from the baseline, the migrator records those files without replaying them; later files run normally. Keep applied SQL files immutable and append new ordered migrations under `init-lean/`. New files must not reuse a filename already in a ledger, including pre-lean names such as `02-neighborhoods.sql`.

`remote-restore.sh` receives synchronized data on the instance: deltas made and applied by `sync-delta.sh`, or full dumps. PostgreSQL
extension objects in `public` remain installed by the database bootstrap.
