## 概觀

登錄庫在 `https://packages.nabi-lang.org/api/v1/` 提供幾種公開的讀取：套件的版本及其發布者、套件的搜尋、套件的每日下載次數、某個版本的 README、原始碼壓縮檔與文件、所有套件的文件狀態，以及安全性公告。這些讀取不需要權杖。寫入操作（`nabi publish`、`nabi yank`、擁有者、受信任的發布者）需要權杖，透過 `nabi` 進行，本頁不加說明。

```sh
curl https://packages.nabi-lang.org/api/v1/packages/json
curl -H 'Accept: application/json' https://packages.nabi-lang.org/api/v1/packages/json
```

## 格式

除非要求 JSON，回應一律是 NABION（`application/nabion`），也就是 `nabi.nabion` 的格式。以下方式可以要求 JSON：

- `Accept: application/json`，或任何將 `application/json` 排在 `application/nabion` 之前的 `Accept`；
- 或在位址加上 `?format=json`（`?format=nabion` 不論 `Accept` 為何都要求 NABION）。

其他 `format` 值會回應 400。在 JSON 中，結構是物件（名稱省略），`none` 是 `null`，元組是陣列；變體是表示其路徑的字串，帶有資料時則是只有一個成員的物件，鍵為路徑、值為資料（`Dep::path("../x")` 即 `{"Dep::path": "../x"}`）。每個回應都帶有 `Vary: Accept`。

所有公開讀取都帶有 `Access-Control-Allow-Origin: *`，因此任何網站上的頁面都能用 `fetch` 讀取。它們屬於簡單請求：除了 `Accept` 之外不要傳送任何標頭，否則瀏覽器會先送出 `OPTIONS` 請求，而 API 會拒絕它（405）。

## 套件

`GET /api/v1/packages/<name>`

該套件及其在索引中的所有版本，由舊到新排列。

| 欄位                            | 意義                                                                            |
| ------------------------------- | ------------------------------------------------------------------------------- |
| `name`, `native`                | 請求時使用的名稱；`false`（在 `/api/v1/native/<name>` 下為 `true`，即原生套件） |
| `owners`                        | 可以發布該套件的帳戶：`{ id, login }`，即 GitHub 的數字 id 與登入名稱           |
| `orgs`                          | 顯示為擁有者的組織與團隊：`{ id, login }`                                       |
| `versions`                      | 各個 `Version`，見下文                                                          |
| `official`                      | 其最新版本是否為官方版本，也就是由 nabi-lang 組織發布                           |
| `downloads`, `recent_downloads` | 所有版本壓縮檔的下載次數：總計，以及最近 90 天                                  |

每個 `Version`：

| 欄位                                       | 意義                                                                                                                                                                   |
| ------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `version`                                  | 語意化版本號                                                                                                                                                           |
| `yanked`, `yank_message`                   | 是否已撤回（新的相依解析會略過它），以及原因（未說明時為 `none`）                                                                                                      |
| `removed`                                  | 登錄庫下架它的原因；未下架時為 `none`                                                                                                                                  |
| `deps`                                     | 相依套件，與索引行中的寫法相同                                                                                                                                         |
| `meta`                                     | 發布時附帶的資訊：`description`、`license`、`keywords`、`categories`、`repository` 等（只含有提供的欄位）                                                              |
| `has_readme`                               | 是否隨版本傳送了 README（請見 README）                                                                                                                                 |
| `archive`                                  | 原始碼壓縮檔的 `{ sha256, size, url }`；登錄庫未保存時為 `none`                                                                                                        |
| `downloads`, `recent_downloads`            | 其壓縮檔的下載次數：總計，以及最近 90 天（以 UTC 日計算，含當天）                                                                                                      |
| `published_by`, `yanked_by`, `unyanked_by` | `{ id, login, at }`：GitHub 帳戶與 unix 時間；受信任發布時為儲存庫擁有者，並附帶 `via { repository, workflow, ref, run_id, run_attempt, owner_id }`；未記錄時為 `none` |
| `official`                                 | 是否由 nabi-lang 組織發布                                                                                                                                              |

`GET /api/v1/native/<name>` 對原生套件（由索引描述的 C 函式庫）回應相同的內容；原生套件沒有壓縮檔，下載次數為 0。

## 搜尋

`GET /api/v1/search?q=<words>`

名稱、描述或關鍵字中包含 `q` 的每個詞（以空格分隔）的套件，與 `nabi search` 列出的相同：不區分大小寫，`-` 與 `_` 視為相同。排序與網站的搜尋相同：名稱與整個查詢相同的套件，接著是名稱以查詢開頭的套件、名稱包含查詢的套件、以查詢為關鍵字的套件，最後是其餘的套件；符合程度相同時官方套件在前，接著是下載量（所有版本、全部期間）較多的，然後依名稱排序。在 `q` 中加入 `official:yes`（或 `official:no`）只保留官方套件（或只保留其餘的套件），與網站相同。加上 `native=1` 會一併列出原生套件（預設的 `native=0` 不列出）。所有版本都已撤回的套件不列出。

結果分頁回傳：`per_page`（1 到 100，預設 100）和 `page`（從 1 開始，預設 1）。超出末尾的頁為空。

未要求格式時（沒有 `format`，且 `Accept` 既未指定 JSON 也未指定 NABION），回應是 JSON，為該頁的套件清單，全部結果的數量在 `X-Total-Count` 中：

| 欄位          | 意義                                               |
| ------------- | -------------------------------------------------- |
| `name`        | 套件名稱                                           |
| `version`     | 最新版本（未撤回的最高版本，正式版優先於預發布版） |
| `description` | 網站上顯示的描述；沒有時為 `""`                    |
| `keywords`    | 發布時的關鍵字                                     |
| `native`      | 是否為原生套件                                     |
| `official`    | 是否為官方套件                                     |

```sh
curl 'https://packages.nabi-lang.org/api/v1/search?q=json+parser'
```

```json
[{"name":"json","version":"1.2.0","description":"JSON parser and writer","keywords":["json","parser"],"native":false,"official":true}]
```

帶上 `format`，或指定 JSON 或 NABION 的 `Accept`（見格式）時，回應改為一筆記錄：`Search { query, fixed, total, page, per_page, packages }`，`total` 為全部結果的數量，`packages` 中每一項都有上表的欄位，以及 `downloads`（至今所有版本的下載量）、`bin`（是否有執行檔）與 `library`（是否為標準函式庫層級）。另有兩個參數，供網站的搜尋框使用：`fix=1` 在沒有結果符合 `q` 時，把各處都找不到的詞換成最接近的名稱、名稱的一部分或關鍵字再搜尋（同網站的「以下是 .. 的結果」），`fixed` 給出該查詢（結果屬於 `q` 時為 `""`）；`library=1` 一併列出標準函式庫層級（`std`、`core`、`bare`，`version` 為 `""`）。

```sh
curl 'https://packages.nabi-lang.org/api/v1/search?q=json&per_page=20&page=2&format=json'
```

```json
{"query":"json","fixed":"","total":31,"page":2,"per_page":20,"packages":[..]}
```

`q` 缺少或為空、長於 256 位元組或多於 16 個詞，`native`、`fix` 或 `library` 不是 `0` 或 `1`，或 `page`、`per_page` 超出範圍時，回應 400 與 `{"message": ".."}`（要求 NABION 時為 `Error { message: ".." }`）；登錄庫建立套件清單期間回應 503。搜尋計入讀取的速率限制。

## README

`GET /api/v1/packages/<name>/<version>/readme`

隨該版本傳送的 README，型別為 `text/markdown`；在 JSON 中為 `{ "name", "version", "readme" }`。如果該版本發布時沒有 README，回應 404。`/api/v1/native/` 下也有此端點。

## 下載

`GET /api/v1/packages/<name>/<version>/download`

該版本的原始碼壓縮檔（`application/gzip`；所有路徑都在 `<name>-<version>/` 之下），即發布時保存的內容。請用該版本的 `archive.sha256` 驗證它，索引行中也有這個值。它的格式不隨 `Accept` 改變。每個回應完整壓縮檔的 `GET` 計為一次下載；`HEAD`、`304` 或錯誤不計。

## 下載記錄

`GET /api/v1/packages/<name>/downloads`

套件的原始碼壓縮檔（見下載）在有下載的每一天的下載次數，由早到晚：`Downloads { name, days }`，每一天為 `Day { date, downloads, versions }`：`date` 是日期（UTC，`2026-12-01`），`downloads` 是所有版本的合計，`versions` 是每個版本的 `{ version, downloads }`。未列出的日子沒有下載。記錄從登錄庫開始保存之日算起，當天的次數會在當天持續增加。套件的頁面以長條圖顯示最近 90 天。

```sh
curl 'https://packages.nabi-lang.org/api/v1/packages/json/downloads?format=json'
```

```json
{"name":"json","days":[{"date":"2026-12-01","downloads":3,"versions":[{"version":"1.2.0","downloads":3}]}]}
```

## 文件

`GET /api/v1/packages/<name>/<version>/docs`

登錄庫在該版本發布時為其產生的文件：`PackageDocs { name, version, status, by, api }`。`status` 為 `{ state, message, at }`，`state` 是 `ok`、`nolib`（沒有函式庫，因此沒有文件）或 `failed`（`message` 說明原因），`at` 是產生文件的時間（Unix 秒）。`by` 說明文件由什麼產生：`nabi <版本>` 是編譯器的 `nabi doc`（在沙箱中、不連網執行），`scan` 是不編譯、直接讀取原始碼，編譯器無法產生文件時登錄庫改用它，此時 `message` 說明原因（`scanned from the source: nabi doc could not build them: ..`）。`api` 是依 `nabi doc` 的版面排列的公開模組。尚未產生文件時回應 404。[docs.nabi-lang.org](https://docs.nabi-lang.org/zh-hant/packages) 負責呈現這些文件。

`GET /api/v1/docs`

所有套件（已下架的除外），格式為 `{ name, description, deps, official, versions }` 的串列：`deps` 列出最新版本的一般相依套件，每個版本為 `{ version, yanked, repository, rev, docs, at, by }`，`docs` 是其文件的 `state`，未產生文件時為 `""`；`at` 與 `by` 同上（較新的登錄庫重新產生文件時，`at` 會改變）。

## 安全性公告

`GET /api/v1/advisories`

所有已發布的[安全性公告](/zh-hant/advisories)，由新到舊排列，包含已撤銷的公告（設有 `withdrawn`）。在 JSON 中，每則公告是一筆 [OSV](https://ossf.github.io/osv-schema/) 記錄（schema 1.6.0），放在 `{"advisories": [..]}` 中；在 NABION 中為 `Advisories { advisories: [Advisory { .. }] }`，其中 OSV 的 `type` 寫作 `kind`。`?package=<name>` 只保留提及該套件的公告。

```sh
curl 'https://packages.nabi-lang.org/api/v1/advisories?format=json'
```

`GET /api/v1/advisories/<id>` 回應單則公告（例如 `NABI-2026-0001`），`GET /api/v1/packages/<name>/advisories` 回應某個套件的公告。一筆記錄：

| 欄位                                 | 意義                                                                                                                                                                                                  |
| ------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `id`                                 | `NABI-<year>-<number>`                                                                                                                                                                                |
| `aliases`                            | 同一漏洞在其他地方的編號：`CVE-..`、`GHSA-..`                                                                                                                                                         |
| `summary`, `details`                 | 一行摘要；Markdown 內文                                                                                                                                                                               |
| `affected`                           | 每項為 `{ package: { ecosystem: "Nabi", name }, ranges, versions }`；範圍為 `{ type: "SEMVER", events }`，每個事件是 `introduced`（`"0"` 表示從第一個版本起）、`fixed`、`last_affected`、`limit` 之一 |
| `severity`                           | `{ type: "CVSS_V3", score: "CVSS:3.1/.." }`（或 `CVSS_V4`）；可以為空                                                                                                                                 |
| `references`                         | `{ type, url }`；第一項是本站上的公告頁面                                                                                                                                                             |
| `credits`                            | `{ name, contact, type }`                                                                                                                                                                             |
| `published`, `modified`, `withdrawn` | RFC 3339 時間，UTC；`withdrawn` 只出現在已撤銷的公告上                                                                                                                                                |

當某個範圍涵蓋一個版本（依 OSV 的規則計算：從每個 `introduced` 到下一個 `fixed`，或直到並包含 `last_affected`），或 `versions` 列出了它，且公告未被撤銷時，該版本即受影響。套件頁面與版本頁面會顯示影響它們的公告。

## 刪除版本

`DELETE /api/v1/packages/<name>/<version>`

這是本頁說明的唯一一種寫入操作，因為 `nabi` 沒有對應的指令：版本發布後 72 小時內，只要沒有其他套件的任何版本相依於該套件，擁有者就可以刪除該版本。它需要一個帶有 `yank` 權限範圍的帳戶權杖（`Authorization: Bearer pkg_..`），回應為 `Deleted { name, version }`。

```sh
curl -X DELETE -H "Authorization: Bearer $TOKEN" https://packages.nabi-lang.org/api/v1/packages/json/0.3.1
```

該版本的那一行會從索引中移除，其壓縮檔、README 與文件會從登錄庫中移除，它的版本號不會再被發布。超過 72 小時，或已有其他套件相依於它時，回應為說明原因的 `409`：此時請改用 `nabi yank <name>@<version>` 將它撤回。該套件的擁有者會收到電子郵件通知。帳戶頁面會列出仍可刪除的版本，並提供一個會再次確認的刪除按鈕。

## 索引

`GET /index/<file>`

透過 HTTP 逐一檔案提供[索引](https://github.com/nabi-lang/packages-index)，供寫成 `sparse+https://packages.nabi-lang.org/index` 的用戶端（`sources.nabion` 中索引的鏡像）讀取：`config.nabion`、套件的檔案（`1/a`、`2/ab`、`3/n/num`、`ge/om/geom`，每個版本一行），以及 `native/` 下的原生套件檔案（`native/zl/ib/zlib`）。每個檔案都是 `text/plain; charset=utf-8`，與登錄庫最近一次推送的內容相同，因此發布、撤回或刪除會立即可見。

```sh
curl https://packages.nabi-lang.org/index/ge/om/geom
```

回應帶有強 `ETag`、`Last-Modified`（讀取所用索引提交的時間）與 `Cache-Control: public, max-age=0, s-maxage=10, must-revalidate`：在 `If-None-Match` 中送回 `ETag`，或在 `If-Modified-Since` 中送回該日期，即可得到沒有內文的 `304`；兩者都送出時以 `If-None-Match` 為準。前端的 CDN 最多保留檔案 10 秒。不是上述檔案的路徑（`.git`、`..`、`README.md`、空段）或索引中沒有的檔案回應 `404`，`GET` 或 `HEAD` 以外的方法回應 `405`；回應為純文字。

## 徽章

`GET /packages/<name>/badge.svg`

顯示最新版本的 SVG 徽章，可放進 README，套件頁面上提供對應的 Markdown：

```md
[![json on packages.nabi-lang.org](https://packages.nabi-lang.org/packages/json/badge.svg)](https://packages.nabi-lang.org/packages/json)
```

## 訂閱源

`GET /feed.atom`、`GET /packages/<name>/feed.atom`

新版本的 Atom 訂閱源（`application/atom+xml`）：所有套件最新的 50 個版本，以及單一套件最新的 50 個版本，每個項目都連結到該版本的頁面。訂閱閱讀器可以從首頁、套件清單和每個套件的頁面找到它們。

## 快取

可快取的回應（README 一分鐘、文件一小時、壓縮檔一天）帶有 `ETag`；在 `If-None-Match` 中將它送回，即可得到沒有內文的 `304`。套件資訊、下載記錄、搜尋、文件串列與安全性公告一律不快取（`no-store`）。索引檔案每次使用時都會驗證（見索引）。

## 速率限制

每個位址每分鐘最多可對 `/api/v1/`（以及網站上的搜尋與不存在的套件頁面）進行 300 次讀取，對 `/index/` 進行 2000 次讀取。超過後回應為帶有 `Retry-After: 60` 的 `429`：請等待相應的秒數。`GET /api/health` 不受限制。

## 錯誤

錯誤由狀態碼與 `Error { message: ".." }`（JSON 中為 `{"message": ".."}`）組成，訊息會說明應改為怎麼做。訊息為英文。

| 狀態碼   | 時機                                                                               |
| -------- | ---------------------------------------------------------------------------------- |
| 400      | `format` 無效，或搜尋無效（見搜尋）                                                |
| 401, 403 | 沒有權杖就要求刪除，或所用權杖無權刪除該套件                                       |
| 404      | 沒有這樣的套件、版本、README、壓縮檔、文件、安全性公告或索引檔案，或沒有這樣的路由 |
| 405      | 使用了 `GET` 或 `HEAD`（對版本還有 `DELETE`）以外的方法                            |
| 409      | 超過 72 小時後刪除，或刪除其他套件相依的版本：請改為撤回                           |
| 429      | 超過速率限制；請等待 `Retry-After` 秒                                              |
| 451      | 登錄庫已下架該套件或版本；`message` 說明原因                                       |
| 500, 503 | 登錄庫發生錯誤；請稍後再試                                                         |

## 健康檢查

`GET /api/health`

回應 `ok`、網站標示的工具鏈與套件數量，每行一個 `key value`；在無法讀取套件清單期間，回應 `503` 與 `failing`。JSON 中為 `{ "status", "nabi", "packages" }`。
