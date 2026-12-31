#!/bin/bash
# MongoDB の Java ドライバーと依存の jar を weblogic/drivers/ に取得する。
# バージョンは WebLogic Server 26.1.0 に同梱の jnosql-mongodb 1.1.20 が指定するもの。
set -euo pipefail

VERSION=5.13.0

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/pom.xml" <<POM
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>local</groupId>
  <artifactId>mongodb-drivers</artifactId>
  <version>1</version>
  <dependencies>
    <dependency>
      <groupId>org.mongodb</groupId>
      <artifactId>mongodb-driver-sync</artifactId>
      <version>$VERSION</version>
    </dependency>
  </dependencies>
</project>
POM

rm -rf drivers
mvn -q -B -f "$work/pom.xml" \
  org.apache.maven.plugins:maven-dependency-plugin:3.8.1:copy-dependencies \
  -DincludeScope=runtime -DoutputDirectory="$PWD/drivers"
ls drivers
