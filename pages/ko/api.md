## 개요

레지스트리는 `https://packages.nabi-lang.org/api/v1/`에서 몇 가지 공개 읽기에 답합니다. 패키지의 버전과 각 버전을 공개한 사람, 패키지 검색, 패키지의 날짜별 내려받기 수, 버전의 README, 소스 보관본, 문서, 그리고 모든 패키지의 문서 상태입니다. 토큰은 필요 없습니다. 쓰기(`nabi publish`, `nabi yank`, 소유자, 신뢰할 수 있는 게시자)는 토큰이 필요하며 `nabi`로 합니다. 여기서는 다루지 않습니다.

```sh
curl https://packages.nabi-lang.org/api/v1/packages/json
curl -H 'Accept: application/json' https://packages.nabi-lang.org/api/v1/packages/json
```

## 형식

JSON을 요청하지 않으면 답은 `nabi.nabion`의 형식인 NABION(`application/nabion`)입니다. JSON을 받으려면 다음 가운데 하나를 씁니다.

- `Accept: application/json`, 또는 `application/json`을 `application/nabion`보다 높게 매긴 `Accept`
- 주소에 `?format=json` (`?format=nabion`은 `Accept`와 상관없이 NABION을 요청합니다)

그 밖의 `format`은 400입니다. JSON에서 구조체는 객체(이름은 빠집니다), `none`은 `null`, 튜플은 배열이고, variant는 그 경로를 담은 문자열이거나, 데이터가 있으면 경로 하나를 키로 둔 객체입니다(`Dep::path("../x")`는 `{"Dep::path": "../x"}`). 모든 답에는 `Vary: Accept`가 붙습니다.

모든 공개 읽기에는 `Access-Control-Allow-Origin: *`가 붙어, 어느 사이트의 페이지든 `fetch`로 읽을 수 있습니다. 단순 요청이므로 `Accept` 말고는 헤더를 보내지 마십시오. 그러지 않으면 브라우저가 먼저 `OPTIONS` 요청을 보내고, API는 이를 거절합니다(405).

## 패키지

`GET /api/v1/packages/<name>`

패키지와 index에 있는 모든 버전입니다. 오래된 버전부터 나옵니다.

| 필드                            | 뜻                                                                             |
| ------------------------------- | ------------------------------------------------------------------------------ |
| `name`, `native`                | 요청한 이름, `false` (`/api/v1/native/<name>` 아래의 네이티브 패키지는 `true`) |
| `owners`                        | 공개할 수 있는 계정: `{ id, login }`, GitHub의 숫자 id와 로그인                |
| `orgs`                          | 소유자로 보이는 조직과 팀: `{ id, login }`                                     |
| `versions`                      | 아래의 `Version` 목록                                                          |
| `official`                      | 최신 버전이 공식인지: nabi-lang 조직에서 공개했는지                            |
| `downloads`, `recent_downloads` | 모든 버전 보관본의 내려받기 수: 전체, 최근 90일                                |

각 `Version`:

| 필드                                       | 뜻                                                                                                                                                                                        |
| ------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `version`                                  | Semver                                                                                                                                                                                    |
| `yanked`, `yank_message`                   | 철회되었는지(새 의존성 해소는 건너뜁니다)와 그 이유 (밝히지 않았으면 `none`)                                                                                                              |
| `removed`                                  | 레지스트리가 게시를 중단한 이유. 중단하지 않았으면 `none`                                                                                                                                 |
| `deps`                                     | index 줄에 있는 그대로의 의존성                                                                                                                                                           |
| `meta`                                     | 공개할 때 함께 보낸 것: `description`, `license`, `keywords`, `categories`, `repository` 등 (보낸 필드만)                                                                                 |
| `has_readme`                               | README를 함께 보냈는지 (README 참고)                                                                                                                                                      |
| `archive`                                  | 소스 보관본의 `{ sha256, size, url }`. 레지스트리가 두지 않았으면 `none`                                                                                                                  |
| `downloads`, `recent_downloads`            | 보관본 내려받기 수: 전체, 최근 90일 (UTC 기준 날, 오늘 포함)                                                                                                                              |
| `published_by`, `yanked_by`, `unyanked_by` | `{ id, login, at }`: GitHub 계정과 unix 시각. 신뢰할 수 있는 게시는 저장소 소유자이며 `via { repository, workflow, ref, run_id, run_attempt, owner_id }`가 붙습니다. 기록이 없으면 `none` |
| `official`                                 | nabi-lang 조직에서 공개했는지                                                                                                                                                             |

`GET /api/v1/native/<name>`은 네이티브 패키지(index가 설명하는 C 라이브러리)에 대해 같은 답을 줍니다. 보관본은 없고, 내려받기 수는 0입니다.

## 검색

`GET /api/v1/search?q=<words>`

이름, 설명, 키워드에 `q`의 모든 단어(공백으로 나눔)가 들어 있는 패키지를 `nabi search`처럼 나열합니다. 대소문자는 가리지 않고, `-`와 `_`는 같습니다. 순서는 사이트 검색과 같습니다. 이름이 검색어 전체와 같은 패키지, 이름이 검색어로 시작하는 패키지, 이름에 검색어가 들어 있는 패키지, 검색어가 키워드인 패키지, 나머지 순이며, 같은 순위에서는 공식 패키지가 먼저, 그다음 내려받기(모든 버전, 전체 기간)가 많은 순, 그다음 이름순입니다. `q`에 `official:yes`(또는 `official:no`)를 넣으면 사이트에서처럼 공식 패키지만(또는 나머지만) 남깁니다. `native=1`을 붙이면 네이티브 패키지도 넣습니다(기본값 `native=0`은 넣지 않습니다). 모든 버전이 철회된 패키지는 빠집니다.

결과는 페이지로 나뉩니다. `per_page`(1부터 100까지, 기본값 100)와 `page`(1부터, 기본값 1)로 고릅니다. 끝을 넘은 페이지는 비어 있습니다.

형식을 요청하지 않으면(`format`이 없고 `Accept`가 JSON도 NABION도 지정하지 않으면) 답은 JSON이며, 그 페이지 패키지의 목록입니다. 전체 결과 수는 `X-Total-Count`에 있습니다.

| 필드          | 뜻                                                                  |
| ------------- | ------------------------------------------------------------------- |
| `name`        | 패키지 이름                                                         |
| `version`     | 최신 버전(철회되지 않은 가장 높은 버전, 프리릴리스보다 릴리스 우선) |
| `description` | 사이트에 보이는 설명. 없으면 `""`                                   |
| `keywords`    | 공개할 때의 키워드                                                  |
| `native`      | 네이티브 패키지인지                                                 |
| `official`    | 공식 패키지인지                                                     |

```sh
curl 'https://packages.nabi-lang.org/api/v1/search?q=json+parser'
```

```json
[{"name":"json","version":"1.2.0","description":"JSON parser and writer","keywords":["json","parser"],"native":false,"official":true}]
```

`format`을 붙이거나 JSON 또는 NABION을 지정하는 `Accept`를 보내면(형식 참고) 답은 대신 레코드입니다. `Search { query, fixed, total, page, per_page, packages }`이며, `total`은 전체 결과 수이고 `packages`의 각 항목은 위의 필드와 `downloads`(지금까지 모든 버전의 내려받기 수), `bin`(실행 파일이 있는지), `library`(표준 라이브러리 계층인지)를 가집니다. 사이트의 검색 상자가 쓰는 매개변수가 둘 더 있습니다. `fix=1`은 `q`에 맞는 것이 없을 때, 어디에도 없는 단어를 가장 가까운 이름, 이름의 일부, 키워드로 바꾼 검색어로 찾고(사이트의 "..의 결과를 보여 줍니다"와 같습니다), `fixed`가 그 검색어를 말합니다(결과가 `q`의 것이면 `""`). `library=1`은 표준 라이브러리 계층(`std`, `core`, `bare`, `version`은 `""`)도 넣습니다.

```sh
curl 'https://packages.nabi-lang.org/api/v1/search?q=json&per_page=20&page=2&format=json'
```

```json
{"query":"json","fixed":"","total":31,"page":2,"per_page":20,"packages":[..]}
```

`q`가 없거나 비었거나, 256바이트보다 길거나, 단어가 16개보다 많거나, `native`, `fix`, `library`가 `0`이나 `1`이 아니거나, `page`나 `per_page`가 범위를 벗어나면 `{"message": ".."}`와 함께 400입니다(NABION을 요청했으면 `Error { message: ".." }`). 레지스트리가 패키지 목록을 만드는 동안에는 503입니다. 검색은 읽기 요청 제한에 포함됩니다.

## README

`GET /api/v1/packages/<name>/<version>/readme`

그 버전과 함께 보낸 README를 `text/markdown`으로 줍니다. JSON에서는 `{ "name", "version", "readme" }`입니다. README 없이 공개한 버전이면 404입니다. `/api/v1/native/` 아래에도 있습니다.

## 내려받기

`GET /api/v1/packages/<name>/<version>/download`

공개할 때 보관한 그 버전의 소스 보관본입니다(`application/gzip`, 모든 경로가 `<name>-<version>/` 아래에 있습니다). index 줄에도 있는 버전의 `archive.sha256`과 맞는지 확인하십시오. 형식은 `Accept`에 따라 바뀌지 않습니다. 보관본 전체로 답한 `GET` 하나가 내려받기 한 번으로 셉니다. `HEAD`, `304`, 에러는 세지 않습니다.

## 내려받기 기록

`GET /api/v1/packages/<name>/downloads`

패키지 소스 보관본(내려받기 참고)을 내려받은 날마다 그 수를 오래된 날부터 답합니다. `Downloads { name, days }`이고, 각 날은 `Day { date, downloads, versions }`입니다. `date`는 날짜(UTC, `2026-12-01`), `downloads`는 모든 버전의 합, `versions`는 버전마다의 `{ version, downloads }`입니다. 목록에 없는 날은 내려받기가 없었던 날입니다. 레지스트리가 기록을 남기기 시작한 날부터 있으며, 오늘의 수는 하루 동안 늘어납니다. 패키지 페이지는 최근 90일을 막대로 보여 줍니다.

```sh
curl 'https://packages.nabi-lang.org/api/v1/packages/json/downloads?format=json'
```

```json
{"name":"json","days":[{"date":"2026-12-01","downloads":3,"versions":[{"version":"1.2.0","downloads":3}]}]}
```

## 문서

`GET /api/v1/packages/<name>/<version>/docs`

레지스트리가 그 버전을 공개할 때 만든 문서입니다: `PackageDocs { name, version, status, by, api }`. `status`는 `{ state, message, at }`이고, `state`는 `ok`, `nolib`(라이브러리가 없어 문서도 없음), `failed`(`message`가 이유를 말합니다) 가운데 하나이며, `at`은 문서를 만든 때(유닉스 초)입니다. `by`는 무엇이 만들었는지 말합니다. `nabi <버전>`은 컴파일러의 `nabi doc`(샌드박스 안에서 네트워크 없이 실행)이고, `scan`은 컴파일하지 않고 소스를 읽은 것으로, 컴파일러가 문서를 만들지 못할 때 레지스트리가 대신 씁니다. 그때 `message`가 이유를 말합니다(`scanned from the source: nabi doc could not build them: ..`). `api`는 `nabi doc`이 배치하는 대로의 공개 모듈입니다. 아직 만든 문서가 없으면 404입니다. [docs.nabi-lang.org](https://docs.nabi-lang.org/ko/packages)가 이것을 보여 줍니다.

`GET /api/v1/docs`

모든 패키지(게시 중단된 것은 빠집니다)를 `{ name, description, deps, official, versions }` 목록으로 줍니다. `deps`는 최신 버전의 일반 의존성 이름이고, 각 버전은 `{ version, yanked, repository, rev, docs, at, by }`이며, `docs`는 그 문서의 `state`이고 만든 문서가 없으면 `""`입니다. `at`과 `by`는 위와 같습니다(더 새 레지스트리가 문서를 다시 만들면 `at`이 바뀝니다).

## 버전 삭제

`DELETE /api/v1/packages/<name>/<version>`

`nabi`에 명령이 없어 여기서 다루는 유일한 쓰기입니다. 소유자는 버전을 공개하고 72시간 동안, 다른 패키지의 어떤 버전도 그 패키지에 의존하지 않는 한 버전을 삭제할 수 있습니다. `yank` 권한이 있는 계정 토큰(`Authorization: Bearer pkg_..`)이 필요하며, 답은 `Deleted { name, version }`입니다.

```sh
curl -X DELETE -H "Authorization: Bearer $TOKEN" https://packages.nabi-lang.org/api/v1/packages/json/0.3.1
```

그 버전의 줄은 index에서 빠지고, 보관본, README, 문서는 레지스트리에서 지워지며, 그 버전 번호는 다시 공개할 수 없습니다. 72시간이 지났거나 다른 패키지가 의존하면 답은 그 이유를 말하는 `409`입니다. 그때는 `nabi yank <name>@<version>`으로 철회하십시오. 패키지 소유자에게는 메일 알림이 갑니다. 계정 페이지에는 아직 삭제할 수 있는 버전이 나오고, 삭제 버튼은 한 번 더 묻습니다.

## index 파일

`GET /index/<file>`

[index](https://github.com/nabi-lang/packages-index)를 HTTP로 파일 하나씩 줍니다. `sparse+https://packages.nabi-lang.org/index`라고 적은 클라이언트(`sources.nabion`의 index 미러)가 읽습니다. `config.nabion`, 패키지 파일(`1/a`, `2/ab`, `3/n/num`, `ge/om/geom`, 한 줄이 한 버전), `native/` 아래의 네이티브 패키지 파일(`native/zl/ib/zlib`)이 있습니다. 모두 `text/plain; charset=utf-8`이고, 레지스트리가 마지막으로 push한 그대로이므로 공개, 철회, 삭제가 바로 보입니다.

```sh
curl https://packages.nabi-lang.org/index/ge/om/geom
```

답에는 강한 `ETag`, `Last-Modified`(읽은 index 커밋의 시각), `Cache-Control: public, max-age=0, s-maxage=10, must-revalidate`가 붙습니다. `ETag`를 `If-None-Match`로, 또는 그 날짜를 `If-Modified-Since`로 돌려보내면 본문 없는 `304`를 받습니다. 둘 다 보내면 `If-None-Match`로 정합니다. 앞단의 CDN은 파일을 길어야 10초 보관합니다. 이 파일들이 아닌 경로(`.git`, `..`, `README.md`, 빈 구간)나 index에 없는 파일은 `404`, `GET`, `HEAD` 말고 다른 메서드는 `405`이고, 답은 일반 텍스트입니다.

## 배지

`GET /packages/<name>/badge.svg`

README에 넣을 최신 버전의 SVG 배지입니다. 패키지 페이지에 Markdown이 함께 있습니다.

```md
[![json on packages.nabi-lang.org](https://packages.nabi-lang.org/packages/json/badge.svg)](https://packages.nabi-lang.org/packages/json)
```

## 피드

`GET /feed.atom`, `GET /packages/<name>/feed.atom`

새 버전의 Atom 피드(`application/atom+xml`)입니다. 모든 패키지의 최신 버전 50개와 한 패키지의 최신 버전 50개이며, 각 항목은 그 버전의 페이지로 연결됩니다. 피드 리더는 홈 페이지, 패키지 목록, 각 패키지 페이지에서 피드를 찾습니다.

## 캐시

캐시해도 되는 답(README 1분, 문서 1시간, 보관본 하루)에는 `ETag`가 붙습니다. `If-None-Match`로 돌려보내면 본문 없는 `304`를 받습니다. 패키지 정보, 내려받기 기록, 검색, 문서 목록은 캐시하지 않습니다(`no-store`). index 파일은 쓸 때마다 확인합니다(index 파일 참고).

## 요청 제한

주소마다 1분에 `/api/v1/` 읽기(사이트의 검색과 없는 패키지 페이지 포함)를 300번, `/index/` 읽기를 2000번까지 할 수 있습니다. 넘으면 답은 `Retry-After: 60`이 붙은 `429`이니, 그 초만큼 기다리십시오. `GET /api/health`는 제한하지 않습니다.

## 에러

에러는 상태 코드와, 대신 무엇을 하면 되는지 말하는 `Error { message: ".." }`(JSON에서는 `{"message": ".."}`)입니다. 메시지는 영어입니다.

| 상태     | 언제                                                                         |
| -------- | ---------------------------------------------------------------------------- |
| 400      | 잘못된 `format`, 또는 잘못된 검색(검색 참고)                                 |
| 401, 403 | 토큰 없이, 또는 이 패키지를 삭제할 수 없는 토큰으로 삭제를 요청했을 때       |
| 404      | 그런 패키지, 버전, README, 보관본, 문서, index 파일, 경로가 없을 때          |
| 405      | `GET`, `HEAD`(버전에는 `DELETE`) 말고 다른 메서드                            |
| 409      | 72시간이 지났거나 다른 패키지가 의존하는 버전의 삭제: 대신 철회하십시오      |
| 429      | 요청 제한을 넘었을 때. `Retry-After`초만큼 기다리십시오                      |
| 451      | 레지스트리가 패키지나 버전의 게시를 중단했을 때. `message`가 이유를 말합니다 |
| 500, 503 | 레지스트리가 실패했을 때. 나중에 다시 시도하십시오                           |

## 상태 확인

`GET /api/health`

`ok`, 사이트가 밝히는 도구 모음, 패키지 수를 한 줄에 `key value` 하나씩 주거나, 패키지 목록을 읽을 수 없는 동안에는 `503`과 `failing`을 줍니다. JSON에서는 `{ "status", "nabi", "packages" }`입니다.
