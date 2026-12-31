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
