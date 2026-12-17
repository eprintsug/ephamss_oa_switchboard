  # ephamss_oa_switchboard

The OA Switchboard source plugin for EPHAMSS (EPrints Plugins for Harvesting
Article Metadata From Secondary Sources). Implements
`EPrints::Plugin::EPHAMSS::Harvester` for the
[OA Switchboard v2 API](https://bitbucket.org/oaswitchboard/api/src/master/README.md)
so that `ephamss_base` can harvest publication notifications from it. This
ingredient has no knowledge of any other secondary source, and the base
plugin has no knowledge of OA Switchboard - all OA Switchboard specifics
(auth, endpoints, message shape) live here.

## What this provides

- **`EPrints::Plugin::EPHAMSS::Harvester::OASwitchboard`** - the harvester
  subtype an `ephamss_source` record names via its `harvester` field.
  Implements `fetch_records()`, `epdata_from_record()`, `pids_from_record()`
  and `source_data_from_record()`.
- **`EPrints::EPHAMSS::OASwitchboard::Utils`** - the actual API client
  (`LWP::UserAgent`, a polite identifying `User-Agent` header, defensive JSON
  decoding), kept separate from the harvester plugin so it can be reused
  outside a harvest run (e.g. by a future one-off `bin/` backfill script).

- **`bin/oaswitchboard_list <repoid> <sourceid>`** - read-only listing of every
  message the API returns for a source, and whether a harvest would pick it up.

## OA Switchboard API notes that shaped this plugin

- Auth is a JWT obtained via `POST /v2/authorize` with an email/password
  participant account, sent as `Authorization: Bearer <token>` on subsequent
  requests. A fresh token is requested per harvest run rather than cached.
- `GET /v2/messages` has **no server-side date-range filter** (unlike its
  `/v2/report` endpoint) - only pagination (`startrow`/`maxrows`) and
  ordering (`orderby`/`orderdir`). `fetch_messages_in_window()` therefore
  pages through results newest-first and stops as soon as a page's oldest
  message falls before the harvest window's `from_date`, rather than always
  walking full history.
- Messages come in four types (`e1`, `e2`, `p1`, `p2`); only `p1`
  ("publication", carrying full article/author/journal metadata) is treated
  as candidate-worthy here. `p2`/`e1`/`e2` messages are skipped, not counted
  as harvest errors.
- `address` (the institution's RoR ID) filters messages to those addressed to
  this repository's institution. It's read from
  `$c->{ephamss}->{institution}->{ror_id}` (set once, repository-wide, by
  `ephamss_base`) rather than duplicated onto the source record.

## Known scope gaps

- `epdata_from_record()` maps title, type, publication date, journal
  name/ISSN, DOI and creators only. Charges/APC, funder, and grant data
  present in the OA Switchboard message are not mapped onto any eprint field
  - there's no EPHAMSS-specific field for them yet. Nothing is lost: the
    full message (header + data) is kept verbatim in the transaction's
    `source_data`.
- `eprint_type_from_article_type()` is a small best-effort lookup table for
  OA Switchboard's free-text `article.type` values, defaulting to `article`
  for anything unrecognised - it hasn't been validated against a large
  sample of real messages.
- Only `p1` messages are harvested. `p2` (typically a follow-up/correction to
  an earlier `p1`) is not yet reconciled against the original.
- No support yet for OA Switchboard's webhook/push delivery mode - this
  plugin only polls via `GET /v2/messages`, matching the base plugin's
  scheduled-harvest model.

## Dependencies

- `ephamss_base` - provides the abstract `EPrints::Plugin::EPHAMSS::Harvester`
  API, the `ephamss_source`/`ephamss_transaction` datasets, and scheduled
  harvesting.

## Setup

Not yet packaged for installation - under active development. Once
installable, in addition to `ephamss_base`'s own setup steps:

1. Enable this ingredient for the repository.
2. Add an `ephamss_source` record (Admin > Harvest Sources) with:
   - `harvester`: `OASwitchboard`
   - `api_endpoint`: `https://api.oaswitchboard.org` (or
     `https://sandboxapi.oaswitchboard.org` for testing)
   - `credentials`: `email` / `password` for an OA Switchboard participant
     account
   - `parameters`: `maxrows` (optional; defaults to 50)
