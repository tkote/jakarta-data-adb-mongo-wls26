# Jakarta Data / Jakarta NoSQL on WebLogic Server 26 × Autonomous Database (MongoDB API)

WebLogic Server 26.1.0 の NoSQL System Resource を使い、Jakarta Data のアプリケーションから **Oracle Autonomous Database の MongoDB API** を読み書きするサンプルです。
アプリケーションは、[OCI NoSQL Database Cloud Service 版](https://github.com/tkote/jakarta-data-nosql-wls26)と同じものを、コードもディスクリプタも変えずに使います（Java のコメントにある接続先の記述だけ書き換えています）。

詳しい説明は [qiita/qiita.md](qiita/qiita.md) にあります。

## 前提

- podman、JDK 21 以上、Maven、Python 3 と requests、curl
- Oracle Container Registry で WebLogic Server のライセンスに同意済みであること
- Autonomous Database（MongoDB API を有効化。ネットワークは ACL かプライベート・エンドポイント）
- ORDS 有効で、`CREATE SESSION`、`CREATE TABLE`、`SODA_APP` と表領域の割り当てがあるデータベース・ユーザー

## 手順

```sh
# 1. WebLogic Server を起動する
podman login container-registry.oracle.com
cd weblogic
cp domain.properties.example domain.properties   # password を書き換える（英数字）
./fetch-drivers.sh                               # MongoDB ドライバーを drivers/ に取得
./start.sh
podman ps                                        # (healthy) になるまで待つ
cd ..

# 2. NoSQL リソースを作る
cp .env.example .env                             # <...> を書き換える
python3 nosql_resource.py create

# 3. ビルドしてデプロイする
(cd data-nosql && mvn clean package)
curl -s -k -u admin:<パスワード> -H Accept:application/json -H X-Requested-By:curl \
  -X POST \
  -F 'model={"name":"data-nosql","targets":[{"identity":["servers","AdminServer"]}]}' \
  -F "sourcePath=@data-nosql/target/data-nosql.war" \
  https://localhost:9002/management/weblogic/latest/edit/appDeployments

# 4. 試す
PEOPLE_URL=http://localhost:7001/data-nosql/api/people
curl -X POST $PEOPLE_URL -H 'Content-Type: application/json' -d '{"id":"1","name":"Mary","city":"Chicago"}'
curl $PEOPLE_URL
curl $PEOPLE_URL/1
curl "$PEOPLE_URL?city=Chicago"
curl -X DELETE $PEOPLE_URL/1
```

## 注意

- `.env` と `weblogic/domain.properties` にはパスワードが入るので、コミットしないでください。
- リソースを削除する前にアプリケーションをアンデプロイし、作り直したら再デプロイしてください。
