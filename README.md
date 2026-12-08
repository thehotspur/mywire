# Mywire

[![Package Version](https://img.shields.io/hexpm/v/mywire?style=for-the-badge&color=75618E)](https://hex.pm/packages/mywire)
[![Hex Docs](https://img.shields.io/website?url=https%3A%2F%2Fmywire.hexdocs.pm%2F&style=for-the-badge&label=hex&up_message=docs&up_color=FF891F&down_message=not%20found&down_color=lightgrey)](https://mywire.hexdocs.pm/)
[![Tests](https://img.shields.io/github/actions/workflow/status/thehotspur/mywire/test.yml?branch=main&style=for-the-badge&label=tests)](https://github.com/thehotspur/mywire/actions/workflows/test.yml)

A typed MySQL client for Pooka: bound parameters, verified TLS,
transactions, savepoints and pooled connections. Errors name the kind of
failure and never carry SQL or values.

## Installation

```sh
pooka add mywire
```

## Usage

```pooka
module main

import mywire.{Integer, Text}

main() {
  // A throwaway server for trying this out:
  // docker run -d -e MYSQL_ROOT_PASSWORD=mywire_test -e MYSQL_DATABASE=mywire \
  //   -p 127.0.0.1:53308:3306 mysql:8.4
  let options = mywire.Options("127.0.0.1", 53308, "root", "mywire_test", "mywire")
  let assert Ok(db) = mywire.connect(options)
  let reply = mywire.query(
    db,
    "SELECT UPPER(CAST(? AS CHAR)), CAST(? AS SIGNED) * 2",
    [Text("Emma"), Integer(474)]
  )
  mywire.close(db)
  let assert Ok(found) = reply
  assert found.rows == [[Text("EMMA"), Integer(948)]]
}
```

## Licence

Licensed under the [Apache License, Version 2.0](LICENSE).
