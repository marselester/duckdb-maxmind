# DuckDB MaxMind Extension

This unofficial extension allows DuckDB to read MaxMind databases.

## Quick start

Install the extension from the
[community repository](https://duckdb.org/community_extensions/extensions/maxmind).

```sh
$ duckdb
INSTALL maxmind FROM community;
LOAD maxmind;
```

Query MMDB files using the `read_mmdb()` table function or
one of the scalar functions, e.g., `geolite_city()` or `mmdb_record()`.

```sql
-- Try ".mode line" if you want an untruncated output.
.mode box

-- Sequential scan over blocks of IP networks.
-- Record fields are flattened into top-level columns (e.g., city, country, location).
SELECT network, city.names.en
FROM read_mmdb('./GeoLite2-City.mmdb')
WHERE city.names.en IS NOT NULL
LIMIT 1;

┌─────────────┬───────────┐
│   network   │    en     │
├─────────────┼───────────┤
│ 1.0.64.0/20 │ Hiroshima │
└─────────────┴───────────┘

-- Look up a record by an IP address.
-- Pass an empty string as the third parameter to decode all fields.
SELECT geolite_city(
  './GeoLite2-City.mmdb', '1.0.64.0', ''
).city.names.en AS en;
┌───────────┐
│    en     │
├───────────┤
│ Hiroshima │
└───────────┘

-- Look up a record from any MMDB file.
SELECT mmdb_record(
  './GeoLite2-City.mmdb', '1.0.64.0', 'city'
) -> 'city' -> 'names' ->> 'en' AS en;
┌───────────┐
│    en     │
├───────────┤
│ Hiroshima │
└───────────┘
```

## Usage

An unsigned extension can be installed from a custom repository
or downloaded from a [CI run](https://github.com/marselester/duckdb-maxmind/actions).
Note, you can find the download links at
the [Releases](https://github.com/marselester/duckdb-maxmind/releases) page as well.

```sh
$ duckdb -unsigned
INSTALL maxmind FROM 'https://marselester.com/duckdb-maxmind';
LOAD maxmind;
```

The extension should work on `macos`, `linux`, and `windows` running on `aarch64` (ARM64) or `x86_64`.
It requires DuckDB v1.5.6 or later (v0.13.0 is the last release for DuckDB v1.2.0 to v1.5.5).
Here is how you can build the extension for ARM64 Linux glibc
(use `musl` if you use Alpine Linux, e.g., `aarch64-linux-musl`).

```sh
$ zig build -Doptimize=ReleaseFast -Dtarget=aarch64-linux-gnu
$ duckdb -unsigned
LOAD './zig-out/lib/maxmind.duckdb_extension';
```

Table function `read_mmdb(path)` scans all IP network blocks in the database.
For known GeoLite/GeoIP databases, record fields are flattened into top-level columns
such as city, country, location.
For unknown database types, records are returned in a `record` JSON column.
Use the optional `network` parameter to limit the scan,
for example, `read_mmdb(path, network='1.0.0.0/8')`.
Empty records (empty maps) are excluded by default.
Use `include_empty=true` to include them.

Scalar function `mmdb_record(path, ip, fields)` works with any MMDB file
and returns the record as JSON.
The `fields` parameter is a comma-separated list of record fields to decode.
Pass an empty string to decode all fields.

For known GeoLite/GeoIP databases, typed scalar functions return structs
with a `network` field containing the matched IP network in CIDR notation:

- `geolite_city(path, ip, fields)`
- `geolite_country(path, ip, fields)`
- `geolite_asn(path, ip, fields)`
- `geoip_city(path, ip, fields)`
- `geoip_country(path, ip, fields)`
- `geoip_enterprise(path, ip, fields)`
- `geoip_isp(path, ip, fields)`
- `geoip_connection_type(path, ip, fields)`
- `geoip_anonymous_ip(path, ip, fields)`
- `geoip_anonymous_plus(path, ip, fields)`
- `geoip_ip_risk(path, ip, fields)`
- `geoip_densityincome(path, ip, fields)`
- `geoip_domain(path, ip, fields)`
- `geoip_static_ip_score(path, ip, fields)`
- `geoip_user_count(path, ip, fields)`
- `geoip_regions(path, ip, fields)`
- `geoip_residential_proxy(path, ip, fields)`

A scalar function returns `NULL` when the IP address is invalid or not in the database,
or when its record is empty.
`mmdb_record()` leaves out the fields that a record doesn't have.
A typed function returns a struct where:

- a field that the record doesn't have is `NULL`, but a boolean is `false`
- a requested nested struct is not `NULL`, even if the record doesn't have it,
  so check one of its fields, e.g., `r.city.names IS NULL` instead of `r.city IS NULL`
- a top-level field that `fields` does not request is always `NULL`, even a boolean or a struct

Anonymous-IP has no record, or an empty one, for an address that is not flagged as anonymous.
The whole result is `NULL` then, so `r.is_anonymous` is `NULL` instead of `false`.
The `count_if` counts only `true`, so this query gives the share of requests from flagged addresses:

```sql
SELECT count_if(r.is_anonymous) / count(*) AS anonymous_share
FROM (
    SELECT geoip_anonymous_ip('GeoIP2-Anonymous-IP.mmdb', ip, '') AS r
    FROM your_logs
);
```

To find addresses that are not flagged, use `NOT coalesce(r.is_anonymous, false)`.

## Development

Clone [duckdb-maxmind](https://github.com/marselester/duckdb-maxmind.git) repository
and update its submodules.

```sh
$ git clone https://github.com/marselester/duckdb-maxmind.git
$ cd ./duckdb-maxmind/
$ git submodule update --init --recursive
```

Make sure the extension works by running a DuckDB interactive session.

```sh
$ brew install duckdb
$ zig build duckdb -Doptimize=ReleaseFast
```

Run the lookup benchmark to catch regressions (1M random IPs against GeoLite2-City).

```sh
$ zig build benchmark_lookup -Doptimize=ReleaseFast
```

The C API headers in [duckdb_capi](./duckdb_capi) are from
[DuckDB v1.5.6](https://github.com/duckdb/duckdb/tree/v1.5.6/src/include).
If you update them, set `extension_api_version` in [build.zig](./build.zig)
and regenerate [duckdb.zig](./src/duckdb.zig).

```sh
$ zig translate-c ./duckdb_capi/duckdb_extension.h > src/duckdb.zig
```

Kudos to @habedi for making
[template-duckdb-extension-zig](https://github.com/habedi/template-duckdb-extension-zig).

## Benchmarks

Here are reference results on Apple M2 Pro (DuckDB calls functions from different threads).

### Lookup

1M random IPv4 lookups in GeoLite2-City.

| Type   | All fields | `"city"`    |
|---     |---         |---          |
| Struct | ~2,277,000 | ~6,598,000  |
| JSON   | ~2,751,000 | ~10,569,000 |

<details>

<summary>All fields vs filtered (struct)</summary>

```sh
$ for i in $(seq 1 10); do
    zig build benchmark_lookup -Doptimize=ReleaseFast -- GeoLite2-City.mmdb 1000000 \
      2>&1 | grep 'Lookups Per Second'
  done

  echo '---'

  for i in $(seq 1 10); do
    zig build benchmark_lookup -Doptimize=ReleaseFast -- GeoLite2-City.mmdb 1000000 city \
      2>&1 | grep 'Lookups Per Second'
  done

Lookups Per Second: 2197902
Lookups Per Second: 2290358
Lookups Per Second: 2265682
Lookups Per Second: 2252049
Lookups Per Second: 2288074
Lookups Per Second: 2326026
Lookups Per Second: 2357933
Lookups Per Second: 2261331
Lookups Per Second: 2293548
Lookups Per Second: 2241604
---
Lookups Per Second: 6684181
Lookups Per Second: 6439034
Lookups Per Second: 6669299
Lookups Per Second: 6577242
Lookups Per Second: 6279662
Lookups Per Second: 6626325
Lookups Per Second: 6522102
Lookups Per Second: 6816087
Lookups Per Second: 6768419
Lookups Per Second: 6593591
```

</details>

<details>

<summary>All fields vs filtered (JSON)</summary>

```sh
$ for i in $(seq 1 10); do
    zig build benchmark_lookup_json -Doptimize=ReleaseFast -- GeoLite2-City.mmdb 1000000 \
      2>&1 | grep 'Lookups Per Second'
  done

  echo '---'

  for i in $(seq 1 10); do
    zig build benchmark_lookup_json -Doptimize=ReleaseFast -- GeoLite2-City.mmdb 1000000 city \
      2>&1 | grep 'Lookups Per Second'
  done

Lookups Per Second: 2212455
Lookups Per Second: 2991802
Lookups Per Second: 2815004
Lookups Per Second: 2700960
Lookups Per Second: 1995658
Lookups Per Second: 3057901
Lookups Per Second: 3057749
Lookups Per Second: 2968272
Lookups Per Second: 2796362
Lookups Per Second: 2913820
---
Lookups Per Second: 10731413
Lookups Per Second: 10864050
Lookups Per Second: 10585236
Lookups Per Second: 10268113
Lookups Per Second: 10578769
Lookups Per Second: 10098447
Lookups Per Second: 9932579
Lookups Per Second: 11144855
Lookups Per Second: 10668649
Lookups Per Second: 10822833
```

</details>

### Scan

Full GeoLite2-City scan (5.5M records).

| Query                           | Time    | Decoded fields |
|---                              |---      |---             |
| `SELECT *`                      | ~14.69s | all            |
| `SELECT network, city.names.en` | ~2.29s  | city           |
| `SELECT network`                | ~0.37s  | none           |
| `SELECT count(*)`               | ~0.30s  | none           |

```sh
$ zig build duckdb -Doptimize=ReleaseFast
```

<details>

<summary>SELECT * FROM read_mmdb('GeoLite2-City.mmdb')</summary>

```sql
.timer on
SELECT * FROM read_mmdb('GeoLite2-City.mmdb');
Run Time (s): real 14.691 user 13.839712 sys 0.819652
```

</details>

<details>

<summary>SELECT network, city.names.en FROM read_mmdb('GeoLite2-City.mmdb')</summary>

```sql
.timer on
SELECT network, city.names.en FROM read_mmdb('GeoLite2-City.mmdb');
Run Time (s): real 2.291 user 2.231990 sys 0.057923
```

</details>

<details>

<summary>SELECT network FROM read_mmdb('GeoLite2-City.mmdb')</summary>

```sql
.timer on
SELECT network FROM read_mmdb('GeoLite2-City.mmdb');
Run Time (s): real 0.366 user 0.345688 sys 0.019724
```

</details>

<details>

<summary>SELECT count(*) FROM read_mmdb('GeoLite2-City.mmdb')</summary>

```sql
.timer on
SELECT count(*) FROM read_mmdb('GeoLite2-City.mmdb');
┌────────────────┐
│  count_star()  │
│     int64      │
├────────────────┤
│    5502351     │
│ (5.50 million) │
└────────────────┘
Run Time (s): real 0.302 user 0.293594 sys 0.008287
```

</details>
