# Jakarta Data/NoSQL を WebLogic Server 26 x Autonomous AI Database Mongo APIで試してみた

## 1. はじめに

WebLogic Server 26.1.0 には **NoSQL System Resource**（以下、NoSQL リソース）があり、NoSQL データベースへの接続をサーバー側で定義して、Jakarta Data のリポジトリから使えます。[前回の記事](https://github.com/tkote/jakarta-data-nosql-wls26)では、接続先は OCI NoSQL Database Cloud Service でした。

<!-- TODO: 前回の Qiita 記事の URL に差し替える -->

今回は接続先を **Oracle Autonomous AI Database（ADB）の MongoDB API** に変えて、同じアプリケーションのまま、動作させることができるか、確かめてみました。

先に結果を書くと、**Java のコードもディスクリプタも変えずに動きました**（ソースで直したのはコメントだけです）。必要だったのは、サーバー側の次の2つだけです。

1. MongoDB の Java ドライバーを、サーバーの起動クラスパスに追加する
2. NoSQL リソースのプロバイダーを `mongodb` にして、接続文字列を設定する

```
PersonRepository  @Repository(dataStore = "nosql/person")
  → web.xml       resource-ref nosql/person
  → weblogic.xml  nosql/person → nosql/personNoSqlResource
  → NoSQL リソース（providerName=mongodb）
  → ADB の MongoDB API
```

この記事は、前回を読んでいなくても一から試せるように書いています。
GitHub リポジトリはこちらです。

https://github.com/tkote/jakarta-data-adb-mongo-wls26


## 2. 前提

| 項目 | 使ったもの |
|---|---|
| ホスト | OCI Compute（Oracle Linux 8）、podman |
| WebLogic Server | 26.1.0（コンテナ、JDK 21） |
| データベース | Autonomous Database の MongoDB API |
| MongoDB Java ドライバー | 5.13.0 |
| ホスト側のツール | JDK、Maven 3.9.6、Python 3（requests）、curl |

WebLogic Server は MongoDB プロバイダーをサポートしています。また、MongoDB API 経由の Autonomous Database への接続もサポートします。

## 3. ADB の準備

この章は [Using Oracle AI Database API for MongoDB](https://docs.oracle.com/en/cloud/paas/autonomous-database/serverless/adbsb/mongo-using-oracle-database-api-mongodb.html) に基づきます。

1. **ネットワーク**: アクセス・タイプを「許可された IP および VCN からのみ」（ACL）か、プライベート・エンドポイントにします。ACL の場合は、WebLogic を動かすホストの IP アドレスか VCN を許可します。
2. **MongoDB API の有効化**: ADB の詳細画面の「Tool configuration」→「Edit tool configuration」で、MongoDB API を有効にします。
3. **ユーザー**: Database Actions の「Database Users」で、**Web Access** を有効にしたユーザーを作ります。`DATA` 表領域の割り当てと、`SODA_APP`、`CREATE TABLE`、`CREATE SESSION` が必要です。
4. **接続文字列**: 「Tool configuration」の MongoDB API の「Access URL」をコピーします。

![image.png](https://qiita-image-store.s3.ap-northeast-1.amazonaws.com/0/544382/38958619-e88a-42ea-9cd5-481262034bf0.png)

今回使った接続文字列の形は次のとおりです。

```
mongodb://<ユーザー名>:<パスワード>@<ADB のホスト名>:27017/<ユーザー名>?authMechanism=PLAIN&authSource=$external&ssl=true&retryWrites=false&loadBalanced=true
```

## 4. WebLogic Server の起動

### 4.1 Oracle Container Registry の準備

[Oracle Container Registry](https://container-registry.oracle.com/) にサインインし、Middleware → weblogic のライセンス条項に同意します。ユーザー名のメニューの **Auth Token** で Secret Key を生成し、podman のログインでパスワードの代わりに使います。

```sh
podman login container-registry.oracle.com
```

### 4.2 MongoDB ドライバーを取得する

WebLogic Server には JNoSQL の MongoDB プロバイダー（`jnosql-mongodb-1.1.20.jar`）が同梱されていますが、**MongoDB の Java ドライバーは入っていません**。[ドキュメント](https://docs.oracle.com/en/middleware/standalone/weblogic-server/26.1.0/wlnsq/index.html)には、利用者が用意して対象サーバーの起動クラスパスに置くこと、`WEB-INF/lib` や `DOMAIN_HOME/lib` に置くだけでは不十分なことが書かれています。

作業フォルダに `weblogic/` を作り、次のスクリプトでドライバーと依存の jar を取得します。バージョンは JNoSQL 1.1.20 が指定する 5.13.0 です。

```bash:weblogic/fetch-drivers.sh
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
```

取得されるのは次の4つです。

```
bson-5.13.0.jar
bson-record-codec-5.13.0.jar
mongodb-driver-core-5.13.0.jar
mongodb-driver-sync-5.13.0.jar
```

### 4.3 コンテナを起動する

管理ユーザーの設定を作ります。このイメージは初回起動時にこのファイルを読んでドメインを作ります。

```properties:weblogic/domain.properties
username=admin
password=<管理ユーザーのパスワード（英数字）>
```

```bash:weblogic/start.sh
#!/bin/bash
# WebLogic Server のコンテナを新規に起動する。
# MongoDB ドライバー（weblogic/drivers/*.jar）はサーバーの起動クラスパスに追加する。
set -euo pipefail

TAG=26.1.0.0-generic-jdk21-ol8

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

[ -f domain.properties ] || { echo "domain.properties がありません（domain.properties.example をコピーして作る）" >&2; exit 1; }
compgen -G 'drivers/*.jar' > /dev/null || { echo "ドライバーがありません（先に ./fetch-drivers.sh を実行する）" >&2; exit 1; }

# このフォルダはコンテナの /u01/oracle/properties にマウントする
classpath=$(printf '/u01/oracle/properties/%s:' drivers/*.jar)

# コンテナ内の oracle ユーザー（グループ root）が読めるようにする
chmod 640 domain.properties
chmod -R g+rX drivers

podman run -d -p 7001:7001 -p 9002:9002 \
    --name weblogic \
    -v "$PWD:/u01/oracle/properties:Z" \
    -e PRE_CLASSPATH="${classpath%:}" \
    container-registry.oracle.com/middleware/weblogic:$TAG
```

ポイントは `-e PRE_CLASSPATH=...` です。ドメインの `setDomainEnv.sh` は、この環境変数の内容をクラスパスの先頭に追加します。コンテナの起動時に渡すだけなので、ドメインのファイルの変更やサーバーの再起動は要りません。

```sh
cd weblogic
./fetch-drivers.sh
./start.sh
podman ps      # STATUS が (healthy) になるまで待つ
```

起動クラスパスに入ったことを確認します。

```sh
podman exec weblogic bash -c 'jinfo -sysprops $(jps -l | awk "/weblogic.Server/{print \$1}") | grep -A4 ^java.class.path'
```

## 5. アプリケーション

前回と同じものです。コメントにあった接続先の「Oracle NoSQL」だけを書き換えています。依存は Jakarta Data、Jakarta NoSQL、JAX-RS、CDI の API（すべて `provided`）だけで、データベース固有のコードはありません。

```java:Person.java
package examples.jakartaee.nosql;

import jakarta.nosql.Column;
import jakarta.nosql.Entity;
import jakarta.nosql.Id;

/**
 * Jakarta NoSQL を通じて Autonomous Database（MongoDB API）に保存する Person ドキュメント。
 */
@Entity("Person")
public class Person {

    @Id
    private String id;

    @Column
    private String name;

    @Column
    private String city;

    /**
     * Jakarta NoSQL のマッパーと JSON-B が使う、空の Person を作る。
     */
    public Person() {
    }

    /**
     * Person を作る。
     *
     * @param id Person の識別子
     * @param name 名前
     * @param city 住んでいる都市
     */
    public Person(String id, String name, String city) {
        this.id = id;
        this.name = name;
        this.city = city;
    }

    public String getId() {
        return id;
    }

    public void setId(String id) {
        this.id = id;
    }

    public String getName() {
        return name;
    }

    public void setName(String name) {
        this.name = name;
    }

    public String getCity() {
        return city;
    }

    public void setCity(String city) {
        this.city = city;
    }
}
```

```java:PersonRepository.java（抜粋）
@Repository(dataStore = "nosql/person")
public interface PersonRepository extends CrudRepository<Person, String> {
    List<Person> findByCity(String city);
}
```

`web.xml` で宣言するリソースの型は、プロバイダーに依存しない `DatabaseManager` です。

```xml:WEB-INF/web.xml
<?xml version="1.0" encoding="UTF-8"?>

<web-app xmlns="https://jakarta.ee/xml/ns/jakartaee"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="https://jakarta.ee/xml/ns/jakartaee
                             https://jakarta.ee/xml/ns/jakartaee/web-app_6_1.xsd"
         version="6.1">
    <display-name>Jakarta Data with Jakarta NoSQL</display-name>
    <resource-ref>
        <res-ref-name>nosql/person</res-ref-name>
        <res-type>org.eclipse.jnosql.communication.semistructured.DatabaseManager</res-type>
        <res-auth>Container</res-auth>
        <res-sharing-scope>Shareable</res-sharing-scope>
    </resource-ref>
</web-app>
```

```xml:WEB-INF/weblogic.xml
<?xml version="1.0" encoding="UTF-8"?>

<weblogic-web-app xmlns="http://xmlns.oracle.com/weblogic/weblogic-web-app"
                  xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
                  xsi:schemaLocation="http://xmlns.oracle.com/weblogic/weblogic-web-app
                                      http://xmlns.oracle.com/weblogic/weblogic-web-app/1.9/weblogic-web-app.xsd">
    <resource-description>
        <res-ref-name>nosql/person</res-ref-name>
        <jndi-name>nosql/personNoSqlResource</jndi-name>
    </resource-description>
    <context-root>/data-nosql</context-root>
</weblogic-web-app>
```

## 6. NoSQL リソースの構成

REST 管理 API を呼ぶ Python のスクリプト `nosql_resource.py` で作ります。設定は `.env` に書きます（`cp .env.example .env`）。

```sh:.env（抜粋）
WLS_ADMIN_PASSWORD=<管理ユーザーのパスワード>
NOSQL_RESOURCE_NAME=personNoSqlResource
NOSQL_PROVIDER=mongodb
NOSQL_DATABASE_TYPE=DOCUMENT
NOSQL_USER=<データベースのユーザー名>
NOSQL_PASSWORD=<データベースのパスワード>
NOSQL_DATABASE=<データベースのユーザー名>
NOSQL_MONGODB_URL=mongodb://{user}:{password}@<ADB のホスト名>:27017/{user}?authMechanism=PLAIN&authSource=$external&ssl=true&retryWrites=false&loadBalanced=true
```

`{user}` と `{password}` は、スクリプトがパーセント・エンコードして置き換えます。

```sh
python3 nosql_resource.py create
```

設定されるプロパティは2つです。

| プロパティ | 値 |
|---|---|
| `jnosql.document.database` | データベース名。ADB ではスキーマ（ユーザー）がデータベースに当たります |
| `jnosql.mongodb.url` | 接続文字列 |

接続文字列はパスワードを含むので、REST の `value` ではなく `encryptedValue` で送ります。平文を送れば、サーバーが暗号化して保存します。

```xml:config/nosql/personNoSqlResource-nosql.xml（抜粋）
<property>
  <name>jnosql.mongodb.url</name>
  <encrypted-value-encrypted>{AES256}...</encrypted-value-encrypted>
</property>
```

リソースの作成時には接続テストは行われません。接続の誤りは、使うときに初めて分かります。

## 7. ビルドとデプロイ

```sh
(cd data-nosql && mvn clean package)

curl -s -k -u admin:<パスワード> -H Accept:application/json -H X-Requested-By:curl \
  -X POST \
  -F 'model={"name":"data-nosql","targets":[{"identity":["servers","AdminServer"]}]}' \
  -F "sourcePath=@data-nosql/target/data-nosql.war" \
  https://localhost:9002/management/weblogic/latest/edit/appDeployments
```

応答の `state` が `STATE_COMPLETED`、`progress` が `success` なら完了です。

## 8. テスト

```sh:APIのURL
PEOPLE_URL=http://localhost:7001/data-nosql/api/people
```

| 操作 | コマンド（`-H` は省略） | 結果 |
|---|---|---|
| 作成 | `POST $PEOPLE_URL`（id 1 と 2） | 201 |
| 一覧 | `GET $PEOPLE_URL` | 2件 |
| 1件 | `GET $PEOPLE_URL/1` | `{"city":"Chicago","id":"1","name":"Mary"}` |
| `findByCity` | `GET "$PEOPLE_URL?city=Chicago"` | Mary の1件 |
| 同じ id で作成 | `POST`（id 1、city を Seattle に） | 201。件数は増えず、置き換わる |
| 存在しない id | `GET $PEOPLE_URL/999` | 404 |
| 削除 | `DELETE $PEOPLE_URL/1` | 204。その後の `GET` は 404 |

作成は次のように実行します。

```sh
curl -X POST $PEOPLE_URL -H 'Content-Type: application/json' -d '{"id":"1","name":"Mary","city":"Chicago"}'
```

## 9. ADB に入ったデータ

`Person` コレクションができ、ドキュメントは次のような形です。

```json
{"_id": "2", "city": "Boston", "name": "John"}
```

ADB 側から見ると、コレクションは表で、以下のような構成になっています。

- ユーザーのスキーマに、表 `Person` とシノニム `PERSON` ができている
- 表の列は `DATA`（JSON）、`RESID`（RAW）、`ETAG`（RAW）
- ドキュメントは `DATA` 列に入る
- 索引は `_id` の1つだけ

ドキュメントの中身は、Database Actions や SQL クライアントで参照できます。

```sql:ドキュメントを JSON の文字列のまま取り出す場合
SQL> SELECT JSON_SERIALIZE(data) FROM PERSON;

JSON_SERIALIZE(DATA)                         
____________________________________________ 
{"_id":"2","city":"Boston","name":"John"} 
```

```sql:キーを列のように取り出す場合
SQL> SELECT
  2      f.data."_id".string() AS id,
  3      f.data.name.string()  AS name,
  4      f.data.city.string()  AS city
  5* FROM PERSON f;

ID    NAME    CITY      
_____ _______ _________ 
2     John    Boston    
```

表 `Person` を直接指定する場合は、大文字・小文字が区別されるので `"Person"` と二重引用符で囲む必要があります。上の例では、シノニム `PERSON` を使っているので引用符は要りません。このドット記法では表の別名（`f`）が必要です。`_id` のように `_` で始まるキーも二重引用符で囲みます。

<!-- TODO: Database Actions で Person 表を参照した画面 -->

## 10. 前回（OCI NoSQL Database）との違い

| 項目 | OCI NoSQL Database | ADB の MongoDB API |
|---|---|---|
| Java のコード、`pom.xml`、ディスクリプタ | ― | 変更なし（Java はコメントのみ修正） |
| ドライバー | サーバーに同梱 | 利用者が起動クラスパスに追加 |
| プロバイダー | `oracle-nosql` | `mongodb` |
| 認証 | インスタンス・プリンシパル | データベースのユーザー名とパスワード |
| データの入れ物 | 指定した名前の表1つに全エンティティ | エンティティごとのコレクション（表） |
| 表の形 | `id`、`entity`、`content`（JSON） | `DATA`（JSON）、`RESID`、`ETAG` |
| ID | `Person:1` | `_id` が `"1"` |
| `jnosql.document.database` | 表の名前 | データベース（スキーマ）名 |

OCI NoSQL Database と Autonomous AI Database を直接比較してもあまり意味は無いかもしれませんが...

## 11. まとめ

- Jakarta Data のアプリケーションは、**コードもディスクリプタも変えずに**、接続先を OCI NoSQL から ADB の MongoDB API に変えられました。
- WebLogic Server には MongoDB の Java ドライバーが同梱されていないので、利用者が用意して、対象サーバーの起動クラスパスに入れる必要があります。今回検証したコンテナでは、起動時に `PRE_CLASSPATH` を設定しました。
- リレーショナル・データベースのマッピングに Jakarta Persistence（JPA）があるように、NoSQL データベースには Jakarta NoSQL があります。その上のリポジトリは、どちらにも使える Jakarta Data です。WebLogic Server から、リレーショナルと同じ感覚の抽象化された標準 API で、Autonomous AI Database のドキュメント型データを扱えるのはうれしいですね。

## 12. 参考資料

- [Administering NoSQL Resources for Oracle WebLogic Server](https://docs.oracle.com/en/middleware/standalone/weblogic-server/26.1.0/wlnsq/index.html)
- [Using Oracle AI Database API for MongoDB](https://docs.oracle.com/en/cloud/paas/autonomous-database/serverless/adbsb/mongo-using-oracle-database-api-mongodb.html)
- [Eclipse JNoSQL databases](https://github.com/eclipse-jnosql/jnosql-databases)
- [Jakarta Data 1.0](https://jakarta.ee/specifications/data/1.0/)
- [Jakarta NoSQL 1.0](https://jakarta.ee/specifications/nosql/1.0/)
