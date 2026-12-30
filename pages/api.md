## Overview

The registry answers a few public reads at `https://packages.nabi-lang.org/api/v1/`: a package's versions and who published them, a search of the packages, a package's downloads by day, a version's README, source archive and docs, every package's docs state, and the security advisories. They need no token. Writes (`nabi publish`, `nabi yank`, owners, trusted publishers) take a token and are made with `nabi`; they are not described here.

```sh
curl https://packages.nabi-lang.org/api/v1/packages/json
curl -H 'Accept: application/json' https://packages.nabi-lang.org/api/v1/packages/json
```

## Formats

Answers are NABION (`application/nabion`), the format of `nabi.nabion`, unless JSON is asked for:

- `Accept: application/json`, or any `Accept` that ranks `application/json` above `application/nabion`;
- or `?format=json` on the address (`?format=nabion` asks for NABION whatever `Accept` says).

Any other `format` is a 400. In JSON a struct is an object (its name dropped), `none` is `null`, a tuple is an array, and a variant is its path as a string, or an object of one member, the path, holding its data (`Dep::path("../x")` is `{"Dep::path": "../x"}`). Each answer carries `Vary: Accept`.

Every public read carries `Access-Control-Allow-Origin: *`, so a page on any site can read it with `fetch`. They are simple requests: send no headers but `Accept`, or the browser asks first with an `OPTIONS` request, which the API refuses (405).

## Package

`GET /api/v1/packages/<name>`

The package and every version in the index, oldest first.

| Field                           | Meaning                                                                                 |
| ------------------------------- | --------------------------------------------------------------------------------------- |
| `name`, `native`                | The name as asked for; `false` (`true` under `/api/v1/native/<name>`, a native package) |
| `owners`                        | Accounts that may publish it: `{ id, login }`, GitHub's numeric id and login            |
| `orgs`                          | Organisations and teams shown as owners: `{ id, login }`                                |
| `versions`                      | Each `Version`, below                                                                   |
| `official`                      | Its latest version is official: published from the nabi-lang organization               |
| `downloads`, `recent_downloads` | Downloads of every version's archive: all, and in the last 90 days                      |

Each `Version`:

| Field                                      | Meaning                                                                                                                                                                                                     |
| ------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `version`                                  | Semver                                                                                                                                                                                                      |
| `yanked`, `yank_message`                   | Yanked (new resolutions skip it), and why (`none` when not given)                                                                                                                                           |
| `removed`                                  | Why the registry took it down; `none` when it did not                                                                                                                                                       |
| `deps`                                     | Dependencies, as the index line has them                                                                                                                                                                    |
| `meta`                                     | What it was published with: `description`, `license`, `keywords`, `categories`, `repository`, .. (only the fields given)                                                                                    |
| `has_readme`                               | A README was sent with it (see README)                                                                                                                                                                      |
| `archive`                                  | `{ sha256, size, url }` of its source archive; `none` when the registry keeps none                                                                                                                          |
| `downloads`, `recent_downloads`            | Downloads of its archive: all, and in the last 90 days (UTC days, today included)                                                                                                                           |
| `published_by`, `yanked_by`, `unyanked_by` | `{ id, login, at }`: the GitHub account and the unix time; for trusted publishing the repository's owner, with `via { repository, workflow, ref, run_id, run_attempt, owner_id }`; `none` when not recorded |
| `official`                                 | Published from the nabi-lang organization                                                                                                                                                                   |

`GET /api/v1/native/<name>` is the same for a native package (a C library the index describes); it has no archives, and its downloads are 0.

## Search

`GET /api/v1/search?q=<words>`

The packages whose name, description or keywords hold every word of `q` (separated by spaces), as `nabi search` lists them: any case, `-` and `_` the same. They are ranked as the site's search ranks them: the package named by the whole query, then names that start with it, names that hold it, packages with it as a keyword, and the rest; among equals official packages first, then the most downloaded (all versions, all time), then by name. `official:yes` (or `official:no`) in `q` keeps only official packages (or only the others), as on the site. Add `native=1` for native packages too (`native=0`, the default, leaves them out). Packages whose every version is yanked are left out.

The results come in pages: `per_page` (1 to 100, 100 by default) and `page` (from 1, 1 by default). A page past the end is empty.

Asked for no format (no `format`, and an `Accept` that names neither JSON nor NABION), the answer is JSON, a list of the page's packages, with the number of all results in `X-Total-Count`:

| Field         | Meaning                                                                   |
| ------------- | ------------------------------------------------------------------------- |
| `name`        | The package's name                                                        |
| `version`     | Its latest version (the highest not yanked, a release over a pre-release) |
| `description` | Its description as the site shows it; `""` when it has none               |
| `keywords`    | Its keywords, as published                                                |
| `native`      | A native package                                                          |
| `official`    | An official package                                                       |

```sh
curl 'https://packages.nabi-lang.org/api/v1/search?q=json+parser'
```

```json
[{"name":"json","version":"1.2.0","description":"JSON parser and writer","keywords":["json","parser"],"native":false,"official":true}]
```

With `format`, or an `Accept` that names JSON or NABION (see Formats), the answer is a record instead: `Search { query, fixed, total, page, per_page, packages }`, `total` being the number of all results and each of `packages` having the fields above and `downloads` (all versions' downloads so far), `bin` (it has an executable) and `library` (a standard library tier). Two more parameters, which the site's search box uses: `fix=1` searches, when nothing matches `q`, for `q` with each word found nowhere replaced by the nearest name, part of a name or keyword (as the site's "Showing results for .."), and `fixed` names that query (`""` when the results are for `q`); `library=1` lists the standard library tiers too (`std`, `core`, `bare`, with `version` `""`).

```sh
curl 'https://packages.nabi-lang.org/api/v1/search?q=json&per_page=20&page=2&format=json'
```

```json
{"query":"json","fixed":"","total":31,"page":2,"per_page":20,"packages":[..]}
```

A `q` that is missing or blank, longer than 256 bytes or of more than 16 words, a `native`, `fix` or `library` other than `0` or `1`, or a `page` or `per_page` out of range, is a 400 with `{"message": ".."}` (`Error { message: ".." }` when NABION was asked for); a 503 while the registry builds its package list. Searches count toward the rate limit of reads.

## README

`GET /api/v1/packages/<name>/<version>/readme`

The README sent with that version, as `text/markdown`; in JSON, `{ "name", "version", "readme" }`. A 404 when the version was published without one. Also under `/api/v1/native/`.

## Download

`GET /api/v1/packages/<name>/<version>/download`

The version's source archive (`application/gzip`; every path under `<name>-<version>/`), as kept at publish. Check it against the version's `archive.sha256`, which the index line carries too. Its format does not change with `Accept`. Each `GET` answered with the whole archive counts one download; a `HEAD`, a `304` or an error does not.

## Download history

`GET /api/v1/packages/<name>/downloads`

The downloads of the package's source archives (see Download) on each day there were any, oldest first: `Downloads { name, days }`, each day being `Day { date, downloads, versions }`: `date` the day (UTC, `2026-12-01`), `downloads` every version's, and `versions` each version's `{ version, downloads }`. A day not listed had none. The days go back to when the registry started keeping them, and today's count grows during the day. The package's page draws the last 90 days.

```sh
curl 'https://packages.nabi-lang.org/api/v1/packages/json/downloads?format=json'
```

```json
{"name":"json","days":[{"date":"2026-12-01","downloads":3,"versions":[{"version":"1.2.0","downloads":3}]}]}
```

## Docs

`GET /api/v1/packages/<name>/<version>/docs`

The docs the registry made of that version when it was published: `PackageDocs { name, version, status, by, api }`. `status` is `{ state, message, at }`, `state` being `ok`, `nolib` (no library, so no docs) or `failed` (`message` says why), `at` when they were made (Unix seconds). `by` says what made them: `nabi <version>`, the compiler's `nabi doc` (run in a sandbox, without the network), or `scan`, the source read without compiling it, which the registry falls back on when the compiler cannot build them; `message` then says why (`scanned from the source: nabi doc could not build them: ..`). `api` is the public modules as `nabi doc` lays them out. A 404 when none were made yet. [docs.nabi-lang.org](https://docs.nabi-lang.org/packages) renders them.

`GET /api/v1/docs`

Every package (taken-down ones left out), as a list of `{ name, description, deps, official, versions }`: `deps` names the latest version's normal dependencies, and each version is `{ version, yanked, repository, rev, docs, at, by }`, `docs` being its docs' `state`, or `""` when none were made, and `at` and `by` as above (docs made again, by a newer registry, have a new `at`).

## Advisories

`GET /api/v1/advisories`

Every published [security advisory](/advisories), newest first, withdrawn ones included (with `withdrawn` set). In JSON each is an [OSV](https://ossf.github.io/osv-schema/) record, schema 1.6.0, in `{"advisories": [..]}`; in NABION, `Advisories { advisories: [Advisory { .. }] }`, where OSV's `type` is `kind`. `?package=<name>` keeps those that name the package.

```sh
curl 'https://packages.nabi-lang.org/api/v1/advisories?format=json'
```

`GET /api/v1/advisories/<id>` is one (`NABI-2026-0001`), `GET /api/v1/packages/<name>/advisories` those of a package. A record:

| Field                                | Meaning                                                                                                                                                                                                       |
| ------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `id`                                 | `NABI-<year>-<number>`                                                                                                                                                                                        |
| `aliases`                            | The same vulnerability elsewhere: `CVE-..`, `GHSA-..`                                                                                                                                                         |
| `summary`, `details`                 | One line; Markdown                                                                                                                                                                                            |
| `affected`                           | Each `{ package: { ecosystem: "Nabi", name }, ranges, versions }`; a range is `{ type: "SEMVER", events }`, each event one of `introduced` (`"0"`: from the first version), `fixed`, `last_affected`, `limit` |
| `severity`                           | `{ type: "CVSS_V3", score: "CVSS:3.1/.." }` (or `CVSS_V4`); may be empty                                                                                                                                      |
| `references`                         | `{ type, url }`; the first is the advisory's page here                                                                                                                                                        |
| `credits`                            | `{ name, contact, type }`                                                                                                                                                                                     |
| `published`, `modified`, `withdrawn` | RFC 3339 times, UTC; `withdrawn` only on a withdrawn one                                                                                                                                                      |

A version is affected when a range covers it (evaluated as OSV says: from each `introduced` up to the next `fixed`, through a `last_affected`) or `versions` lists it, and the advisory is not withdrawn. Package and version pages show the advisories that affect them.

## Deleting a version

`DELETE /api/v1/packages/<name>/<version>`

The one write described here, since `nabi` has no command for it: an owner deletes a version for 72 hours after its publish, while no version of another package depends on the package. It takes an account's token with the `yank` scope (`Authorization: Bearer pkg_..`), and answers `Deleted { name, version }`.

```sh
curl -X DELETE -H "Authorization: Bearer $TOKEN" https://packages.nabi-lang.org/api/v1/packages/json/0.3.1
```

The version's line leaves the index, its archive, README and docs leave the registry, and its number is never published again. Past 72 hours, or once another package depends on it, the answer is a `409` saying so: yank it with `nabi yank <name>@<version>` instead. The package's owners get a notice by mail. The account page lists the versions that may still be deleted, with a Delete button that asks once more.

## Index

`GET /index/<file>`

The [index](https://github.com/nabi-lang/packages-index) over HTTP, one file at a time, for a client that names it `sparse+https://packages.nabi-lang.org/index` (a mirror of the index in `sources.nabion`): `config.nabion`, a package's file (`1/a`, `2/ab`, `3/n/num`, `ge/om/geom`, one line a version) and a native package's under `native/` (`native/zl/ib/zlib`). Each is `text/plain; charset=utf-8`, as the registry last pushed it, so a publish, yank or delete shows at once.

```sh
curl https://packages.nabi-lang.org/index/ge/om/geom
```

An answer carries a strong `ETag`, `Last-Modified` (the time of the index commit it was read from) and `Cache-Control: public, max-age=0, s-maxage=10, must-revalidate`: send the `ETag` back in `If-None-Match`, or the date in `If-Modified-Since`, for a `304` with no body; with both, `If-None-Match` decides. The CDN in front keeps a file 10 seconds at most. A path that is not one of those files (`.git`, `..`, `README.md`, an empty segment) or a file the index does not have is a `404`, a method other than `GET` or `HEAD` a `405`; the answers are plain text.

## Badges

`GET /packages/<name>/badge.svg`

An SVG badge of the latest version for a README, with its Markdown on the package's page:

```md
[![json on packages.nabi-lang.org](https://packages.nabi-lang.org/packages/json/badge.svg)](https://packages.nabi-lang.org/packages/json)
```

## Feeds

`GET /feed.atom`, `GET /packages/<name>/feed.atom`

Atom feeds (`application/atom+xml`) of new versions: the newest 50 of every package, and the newest 50 of one package, each entry linking to the version's page. A feed reader finds them from the home page, the package list and each package's page.

## Caching

An answer that may be cached (READMEs a minute, docs an hour, archives a day) carries an `ETag`; send it back in `If-None-Match` for a `304` with no body. Package info, download history, searches, the docs list and advisories are never cached (`no-store`). The index's files are checked on every use (see Index).

## Rate limits

Each address may make 300 reads a minute of `/api/v1/` (and of searches and missing package pages on the site), and 2000 of `/index/`. Past that the answer is a `429` with `Retry-After: 60`: wait that many seconds. `GET /api/health` is not limited.

## Errors

An error is a status and `Error { message: ".." }` (`{"message": ".."}` in JSON) saying what to do instead.

| Status   | When                                                                                      |
| -------- | ----------------------------------------------------------------------------------------- |
| 400      | A bad `format`, or a bad search (see Search)                                              |
| 401, 403 | A delete without a token, or with one that may not delete this package                    |
| 404      | No such package, version, README, archive, docs, advisory or index file, or no such route |
| 405      | A method other than `GET` or `HEAD` (or `DELETE` of a version)                            |
| 409      | A delete past 72 hours, or of a version another package depends on: yank it instead       |
| 429      | Over the rate limit; wait `Retry-After` seconds                                           |
| 451      | The registry took the package or version down; `message` says why                         |
| 500, 503 | The registry failed; try again later                                                      |

## Health

`GET /api/health`

`ok`, the toolchain the site names and the package count, one `key value` a line, or a `503` and `failing` while the package list cannot be read. In JSON, `{ "status", "nabi", "packages" }`.
