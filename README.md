# J&R Inventory System

An inventory management platform built for a friend's clothing business — specifically for high-volume clothing sales on Shopee. It serves as the single source of truth for stock levels, with real-time tracking during live selling sessions, ukay/RTW batch intake, reservation management, and profit analytics.

## Features

- **Live** — One screen for selling, reserving and receiving stock during Shopee live streams, using `salePrice` instead of the regular price when set, with undo for mistaken entries
- **Variant-Level Tracking** — SKU-based stock management by Size / Color / Fabric combinations
- **Batch Intake Wizard** — 5-step flow for receiving ukay/RTW bales: details → weighing estimate → damages → variant assignment → confirm
- **Stock Movements** — Immutable audit trail of `IN` / `OUT` / `ADJUSTMENT` transactions with price snapshot at movement time for accurate profit history
- **Reservations** — Customer hold system with full state machine (`RESERVED → SHIPPING → SHIPPED`, with `RELEASED`, `CANCELLED`, and `RETURNED` paths)
- **Analytics Dashboard** — Revenue, profit, stock trend visualization, top performers, slow movers, and batch damage rates
- **PWA Support** — Offline-capable, installable on mobile via Serwist (service worker)
- **Excel Export** — Generate reports for Shopee reconciliation
- **Role-Based Access** — `OWNER` and `PARTNER` roles with Google OAuth and email/password authentication

## Tech Stack

| Layer | Technology |
|---|---|
| Framework | Next.js 16.2 (App Router) |
| Database | PostgreSQL 17 + Prisma 7 ORM |
| Auth | NextAuth v4 (Google OAuth + credentials) |
| Styling | Tailwind CSS v4 + shadcn/ui (Base UI) |
| Data fetching | TanStack Query v5 |
| Validation | Zod v4 |
| Charts | Recharts |
| PWA | Serwist v9 |
| Testing | Vitest + Testing Library |
| Deployment | Docker + Tailscale Funnel, driven by `.\jr` (`scripts/jr.ps1`) |

## Project Structure

```
app/
├── api/              # API route handlers (products, variants, batches, movements, reservations, …)
├── batches/          # Batch intake wizard UI
├── dashboard/        # Today: what needs doing, stock value, recent activity
├── analytics/        # Detailed analytics pages
├── live/             # Sell, reserve and receive stock during a live session
├── movements/        # Stock movement log
├── products/         # Product & variant management
├── reservations/     # Reservation management
├── categories/       # Category management
├── settings/         # Markup & system settings
└── export/           # Excel report generation

components/           # Shared UI components (sidebar, forms, variant selector, …)
lib/                  # DB client, auth config, Zod schemas, hooks, API wrapper, rate limiter
prisma/               # schema.prisma + migrations
tests/                # Vitest unit tests (repositories, schemas, API wrapper)
docs/                 # Operational guides (bale counting, etc.)
```

## Getting Started

### Local Development

```bash
# 1. Install dependencies
npm install

# 2. Start a local Postgres instance (or use the dev compose file)
docker compose -f docker-compose.dev.yml up -d

# 3. Configure environment variables
cp .env.example .env   # fill in DATABASE_URL, NEXTAUTH_SECRET, Google OAuth credentials

# 4. Run migrations and generate Prisma client
npx prisma migrate deploy
npx prisma generate

# 5. Create the first OWNER user
npm run create-user -- --email you@example.com --name "Your Name" --role OWNER --password "<at least 8 chars>"

# 6. Start the dev server
npm run dev
```

## Running the Server (Windows PC or laptop)

The live system runs in Docker on one always-on Windows PC: the Next.js app, PostgreSQL 17, and a Tailscale container that gives it a public `https://<name>.<tailnet>.ts.net` address through Tailscale Funnel. Phones and other PCs use that address, so the server needs no port forwarding or fixed IP. Everything is driven by one script, `.\jr`.

### Prerequisites

| What | Why | How to get it |
|---|---|---|
| Windows 10 or 11 (64-bit), 8 GB RAM or more | Docker Desktop needs it | Virtualization must be on in the BIOS. Task Manager → Performance → CPU shows "Virtualization: Enabled" |
| **WSL 2** | Docker Desktop runs Linux containers through it | In PowerShell as Administrator: `wsl --install`, then restart |
| **Docker Desktop** | Runs the app, database and Tailscale | `winget install -e --id Docker.DockerDesktop`, or docker.com. In its Settings → General, tick **Start Docker Desktop when you sign in**. Free for small businesses (under 250 employees and US$10M revenue) |
| **Git** | Downloads the app and its updates | `winget install -e --id Git.Git` |
| **Tailscale account** | The public web address | The auth key comes from the account owner's [admin console](https://login.tailscale.com/admin/settings/keys). HTTPS certificates and Funnel must be allowed in the tailnet ([guide](https://tailscale.com/kb/1223/funnel)) |
| rclone *(optional, recommended)* | Copies each daily backup to Backblaze B2 | `winget install -e --id Rclone.Rclone`. See **Off-site backups** below |

Not needed on the server: Node.js, npm, or the Tailscale Windows app. They all run inside Docker.

### First-time setup

```powershell
git clone https://github.com/rhbntm/jr-inventory.git
cd jr-inventory
.\jr setup
```

`setup` asks only for what it can't work out itself:

1. **Tailscale name**, which becomes the web address, for example `jr-inventory` → `https://jr-inventory.<tailnet>.ts.net`. To keep an address that was used before, first delete the old machine with that name in the Tailscale admin console.
2. **Tailscale auth key.** It's only used for the first login.
3. **Backup to restore** *(optional)*, when the database is empty. Give it a `jr_inventory_….sql.gz` file, for example one downloaded from the Backblaze bucket.
4. **First owner account**, if there are still no users.
5. Whether to set **power settings**, so the PC never sleeps when plugged in and closing the lid does nothing.

It also generates the database password and session secret, builds and starts everything, schedules a **daily backup at 3 AM**, takes a first backup, and prints the web address. Running `.\jr setup` again is safe: it keeps what is already set up.

Afterwards, once, in the [Tailscale admin console](https://login.tailscale.com/admin/machines): open the machine → **⋯ → Disable key expiry**. Otherwise the address stops working after about six months.

### Everyday commands

| Command | What it does |
|---|---|
| `.\jr status` | What is running, the web address, the last backup |
| `.\jr start` / `.\jr stop` / `.\jr restart` | Start or stop everything. Data is kept |
| `.\jr update` | Back up, download the latest version from GitHub, rebuild. Database changes apply automatically |
| `.\jr backup` | Back up now, into `backups\` |
| `.\jr restore <file>` | Replace **all** data with a backup. Asks you to type `RESTORE` and backs up the current data first |
| `.\jr create-user --email … --name … [--role OWNER\|PARTNER] [--password …] [--update]` | Add a user, or reset a password with `--update` |
| `.\jr logs [app\|db\|tailscale]` | Follow the logs. Ctrl+C stops |
| `.\jr reset-tailscale` | Log Tailscale in again with a new `TS_AUTHKEY` from `.env` |

After a power cut or restart, sign in to Windows. Docker Desktop starts and brings the app back up by itself. The app stays down while nobody is signed in, so for an unattended PC set Windows to sign in automatically.

### Settings (`.env`)

`setup` creates `.env`. It holds secrets, so never commit or share it, and keep a copy somewhere safe. Without `POSTGRES_PASSWORD`, the existing database can't be opened.

| Variable | Description |
|---|---|
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | Database login. Generated. Keep the user as `postgres` so backups restore anywhere |
| `NEXTAUTH_SECRET` | Signs login sessions. Generated |
| `NEXTAUTH_URL` | The public address. Filled in from Tailscale |
| `TS_HOSTNAME` / `TS_AUTHKEY` | Tailscale machine name and first-login key |
| `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET` | Optional, for Google sign-in. Add `<NEXTAUTH_URL>/api/auth/callback/google` as a redirect URI in Google Cloud |
| `BACKUP_REMOTE` | Optional rclone destination for off-site backups, e.g. `b2:jr-inventory-backups` |

After editing `.env`, run `.\jr restart`.

### Off-site backups

Backups in `backups\` are lost if the laptop is. To also copy them to Backblaze B2:

1. In Backblaze, go to **Application Keys** and create a key limited to the `jr-inventory-backups` bucket.
2. On the server:
   ```powershell
   rclone config create b2 b2 account <keyID> key <applicationKey>
   ```
3. In `.env`, set `BACKUP_REMOTE=b2:jr-inventory-backups`. Then check with `.\jr backup`, which should say it copied to the bucket.

Results of the scheduled backups are logged in `backups\backup.log`. `.\jr status` shows the last run.

To restore from Backblaze: download the newest `jr_inventory_….sql.gz` from the bucket in the Backblaze web UI, then `.\jr restore <file>`.

### On a Linux server

`docker-compose.yml` works on Linux as is. Create `.env` with the variables above, setting `NEXTAUTH_URL` to `https://<TS_HOSTNAME>.<tailnet>.ts.net`. Then:

```bash
docker compose up -d --build
docker compose logs -f app
```

`backup-db.sh` is the older Linux backup script, meant to run from cron.

## Available Scripts

| Script | Description |
|---|---|
| `npm run dev` | Start Next.js development server |
| `npm run build` | Production build |
| `npm run start` | Serve production build |
| `npm run lint` | Run ESLint |
| `npm run test` | Run Vitest unit tests (needs a test database, see below) |
| `npm run test:ui` | Run Vitest with browser UI |
| `npm run create-user` | Create or invite a user (see below) |

### Users and Google sign-in

Google sign-in is **invite-only**: a Google account can sign in only if its email already exists in the users table.

Owners manage access in **Settings → Users**: invite someone by their Gmail address, change their role, or remove them. Removed users lose access on their next request; their past stock movements stay in the history.

From the command line (e.g. to create the first owner), create a user without a password to invite them for Google sign-in:

```bash
npm run create-user -- --email partner@gmail.com --name "Partner Name" --role PARTNER
```

Add `--password <password>` to allow email/password sign-in too, and `--update` to change an existing user.

### Tests

The test setup **deletes all data** in its database before and after each test. It reads `DATABASE_URL` from `.env.test` (not `.env`) and refuses to run unless the database name ends in `_test`.

```bash
cp .env.test.example .env.test
docker compose -f docker-compose.dev.yml exec db createdb -U postgres jr_inventory_test
DATABASE_URL="postgresql://postgres:postgres@localhost:5435/jr_inventory_test?schema=public" npx prisma migrate deploy
npm test
```

## Key Domain Concepts

See [`CONTEXT.md`](./CONTEXT.md) for the full domain glossary. Key terms:

- **Product** → parent entity (e.g. "Ribbed Tank Top"), belongs to a Category
- **Variant / SKU** → stockable unit differentiated by size, color, fabric
- **StockMovement** → immutable ledger entry (`IN` / `OUT` / `ADJUSTMENT`), price-snapshotted at write time
- **Batch** → one supplier delivery; processed via the 5-step wizard to generate `IN` movements
- **Reservation** → customer hold on a variant quantity; reduces *available* stock without touching `currentStock`
- **Available Stock** = `currentStock − reservedStock`

## Documentation

- [`CONTEXT.md`](./CONTEXT.md) — Domain glossary and architecture reference
- [`docs/developer-guide.md`](./docs/developer-guide.md) — Running, testing and deploying the app
- [`docs/bale-counting-guide.md`](./docs/bale-counting-guide.md) — Step-by-step operator guide for receiving a ukay/RTW bale