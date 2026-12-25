# Mitsubachi DevKit

Mitsubachi のローカル開発プロセスを `lx` で一括管理するリポジトリです。本番・Staging、systemd、デプロイ、サーバープロビジョニングを扱う `mitsubachi-infra` とは設定を共有せず、ローカル固有の責務だけを持ちます。

`mitsubachi-ruby`、`mitsubachi-front`、`mitsubachi-infra` のソースは devkit に含めません。既定では次の兄弟配置を自動検出します。

```text
mitsubachi/
├── mitsubachi-ruby/
├── mitsubachi-front/
├── mitsubachi-infra/
└── mitsubachi-devkit/
```

## 初期セットアップ

```bash
git clone git@github.com:ShioPy0101/mitsubachi-devkit.git
cd mitsubachi-devkit

./lx doctor
./lx setup
```

`doctor` は診断専用で、パッケージや依存をインストールしません。初回は未作成の DB や storage を報告して終了コード 1 になることがあります。表示された OS パッケージを手動で用意してから `setup` を実行してください。

`setup` は次を冪等に行います。

- `runtime/{logs,pids,storage/drive_items,tmp,nginx}` の作成
- 未作成の場合だけ `.env.local` と `config/local.yml` をテンプレートから生成
- `bundle check` に失敗した場合だけ `bundle install`
- `node_modules` がないか、ブランチの依存関係と一致しない場合に `npm install`
- 公式配布の Adminer 5.5.1 を SHA-256 検証付きで `runtime/adminer/` に配置
- Rails の `db:prepare` による development DB の安全な作成と migration
- ローカル Nginx 設定の生成

OS パッケージのインストール、`db:drop`、`db:reset`、`db:purge` は実行しません。依存のインストールを別途行う場合は `./lx setup --skip-dependencies` も利用できます。

PATH を通す場合:

```bash
export PATH="$PATH:/path/to/mitsubachi-devkit"
```

その後は任意のディレクトリから次を実行できます。

```bash
lx pm start
```

## 通常利用

```bash
lx pm start
lx pm status
lx pm logs
lx pm logs ruby
lx pm stop
```

`start` は設定と production safety を確認し、runtime と Nginx 設定を生成してから、PostgreSQL 接続、`db:prepare`、mailpit、ruby、front、nginx、adminer の順で処理します。SMTP依存先を先に利用可能にしてからRailsを起動します。起動済みサービスは PID、プロセス開始情報、healthcheck を確認してスキップするため、繰り返し実行しても多重起動しません。

`stop` は記録された起動ID・PID・プロセスグループを照合してから管理プロセスへ停止を依頼します。管理プロセスが同一グループの子孫へSIGTERMを中継し、グループ全体の終了を待ちます。タイムアウトした場合は管理プロセスからSIGKILLを中継します。PIDが再利用されて照合できない場合は誤停止せず、記録を保持して失敗扱いにします。OSが管理するPostgreSQLや、別途起動したRails、Node、Nginxは停止しません。

ログは `runtime/logs/`、プロセス情報は `runtime/pids/`、ローカルファイルは `runtime/storage/` に置かれ、すべて Git 管理外です。

## URL とポート

```text
Frontend
http://127.0.0.1:3000

Rails API (direct)
http://127.0.0.1:3001

Nginx local proxy / file delivery
http://127.0.0.1:8080

Adminer
http://127.0.0.1:8081

Mailpit Web UI
http://127.0.0.1:8025

Mailpit SMTP
127.0.0.1:1025
```

Frontend には `VITE_API_BASE_URL=http://127.0.0.1:8080` を注入します。API リクエストを Nginx 経由にすることで、Rails の `X-Accel-Redirect` を `runtime/storage/drive_items/` の内部配信へ接続し、Range、`206 Partial Content`、`Content-Range` を本番に近い経路で確認できます。

Adminer のログインではデータベース種別に `PostgreSQL`、サーバーに `127.0.0.1`、データベースに `mitsubachi_ruby_development` を指定してください。ユーザー名とパスワードはローカル PostgreSQL の認証設定に従います。Adminer 自体も `127.0.0.1` のみに bind し、外部ネットワークへは公開しません。

devkitから起動するRailsのdevelopment mailerには、Mailpit (`127.0.0.1:1025`、認証・STARTTLSなし) を明示的に設定します。`mitsubachi-ruby/.env` の `RESEND_API_KEY` や `MAIL_FROM` は変更せず、devkit経由のプロセスにだけローカルSMTP設定を注入します。productionは従来どおりResendを利用します。

## 設定

標準設定は `config/devkit.yml`、ローカル上書きは Git 管理外の `config/local.yml` です。コマンドは shell 文字列ではなく argv 配列で定義します。

兄弟配置でない場合は `.env.local` に絶対パスを設定します。

```dotenv
MITSUBACHI_RUBY_ROOT=/work/mitsubachi-ruby
MITSUBACHI_FRONT_ROOT=/work/mitsubachi-front
MITSUBACHI_INFRA_ROOT=/work/mitsubachi-infra
```

ポート等を変える場合の `config/local.yml` 例:

```yaml
services:
  ruby:
    port: 3101
    command: [bin/rails, server, -b, 127.0.0.1, -p, "3101"]
    healthcheck: http://127.0.0.1:3101/api/health/ready
```

関連する Frontend API URL、Nginx port、healthcheck も同時に整合させてください。

## Production safety

起動・setup の前に次を検査し、該当時は `Refusing to start: production configuration detected.` として停止します。

- `RAILS_ENV` が `development` 以外
- DB 名が `mitsubachi_ruby_development` 以外、または DB host が loopback 以外
- storage が devkit の `runtime/storage` 外
- Frontend/API の host または origin が loopback 以外
- SMTP override がある場合に loopback 以外、または認証が有効

Rails へは `RAILS_ENV=development`、development DB URL、devkit 内 storage を明示的に渡します。本番 DB、本番 storage、production secrets、既存 `.env`、credentials は読み書きしません。

## Nginx ファイル配信の検証

Nginx 設定だけを確認する場合:

```bash
nginx -t \
  -p "$PWD/runtime/nginx/" \
  -c "$PWD/runtime/nginx/nginx.conf"
```

疑似 Rails が返す `X-Accel-Redirect` と Range レスポンスを実プロセスで検証する統合テスト:

```bash
ruby -Itest test/nginx_range_test.rb
```

テストは内部 location への直接アクセスが 404 になること、Range が 206、期待した `Content-Range` と部分 body を返すことも確認します。

## Troubleshooting

### PostgreSQL に接続できない

```bash
pg_isready -d postgresql:///postgres
psql postgresql:///mitsubachi_ruby_development -c 'SELECT 1'
```

既存のローカル PostgreSQL service を手動で起動してください。devkit は PostgreSQL 自体を起動・停止・インストールしません。DB がない場合は `lx setup` の `db:prepare` が development DB だけを作成します。

### port already in use

```bash
lsof -nP -iTCP:3000 -sTCP:LISTEN
lsof -nP -iTCP:3001 -sTCP:LISTEN
lsof -nP -iTCP:8080 -sTCP:LISTEN
lsof -nP -iTCP:8081 -sTCP:LISTEN
lsof -nP -iTCP:1025 -sTCP:LISTEN
lsof -nP -iTCP:8025 -sTCP:LISTEN
```

devkit 管理外のプロセスは自動停止しません。所有者を確認して手動停止するか、`config/local.yml` でポートを変更してください。

### `registry.sock` が使用中

`./lx pm stop --ai` の後も古い内部Rubyが残っている場合は、Linuxで `sudo ss -lxnp | rg 'registry\.sock'` を実行して使用中のPIDを確認します。`ps -fp PID` で以前のDevKitのPumaと確認して停止し、AI開発環境を起動し直してください。

### stale PID

`lx pm status` は PID と起動情報を確認できない場合に `stale` を表示します。プロセスグループが既に消えている stale 記録は `stop` が安全に削除します。PID再利用などで別プロセスが存在する場合は記録を保持し、停止も再起動も中止します。起動時に後続サービスのポート競合などが起きた場合は、その起動処理で開始したサービスを逆順に停止します。プロセス起動時はDevKitの管理プロセスをグループリーダーとして置き、子孫が終了するまでPIDを維持します。

### nginx config error

`lx pm start` は起動前に `nginx -t` を実行します。生成物は直接編集せず、`config/nginx/nginx.conf.erb` または `config/local.yml` を修正してください。Homebrew 等の system nginx 設定や本番 Nginx 設定は変更しません。

### Ruby dependencies 不足

```bash
cd ../mitsubachi-ruby
bundle check
bundle install
```

Ruby は `mitsubachi-ruby/.ruby-version` と同じ 3.4.9 を利用します。

### Node dependencies 不足

```bash
cd ../mitsubachi-front
npm install
npm run dev -- --host 127.0.0.1 --port 3000 --strictPort
```

Frontend は既存の `package-lock.json` と npm scripts を利用します。

### Mailpit 不在

`lx doctor` の案内に従ってMailpitを手動インストールしてください。devkitは自動インストールしません。`mailpit --version` と1025/8025の空きを確認します。

### Adminer / PHP

Adminer 本体は `lx setup` が公式配布元から取得し、固定した SHA-256 と一致した場合だけ配置します。PHP は手動 prerequisite です。

```text
macOS:  brew install php
Ubuntu: sudo apt install php php-pgsql
```

配置し直す場合は `runtime/adminer/index.php` を削除してから `lx setup --skip-dependencies` を実行してください。

### ffmpeg 不在

ffmpeg はメディア処理用の手動 prerequisite です。devkit はインストールや再インストールを行いません。

```text
macOS:  brew install ffmpeg
Ubuntu: sudo apt install ffmpeg
```

## 開発・テスト

外部 gem を使わず Ruby 標準ライブラリと Minitest で実装しています。

```bash
bin/check
```

主なテスト対象は config parser、兄弟リポジトリ検出、production 拒否、setup、doctor、missing command、起動冪等性、stale PID、stop/restart/status、PID 再利用、port conflict、Nginx Range 配信です。

## AI素材管理の開発

`--ai` を指定すると、既存サービスに加え、Ruby内部API、Go音声ワーカー、ローカルのGatewayを起動します。Rubyの内部APIはDevKitが作る所有者専用ディレクトリ内のUnixソケットを使います。Nginxの外部ルートは追加しません。Goの分割処理は既存のFFmpegとFFprobeを使います。

リリース前の構成を確認するときは、次のドラフトを検証用ブランチに組み合わせてください。各リポジトリのmainで利用できる状態になった後はmainを使用します。

| リポジトリ | 検証対象 |
| --- | --- |
| mitsubachi-ruby | [音声素材の復旧と全体補正 #165](https://github.com/ShioPy0101/mitsubachi-ruby/pull/165)、[Gateway上限API #163](https://github.com/ShioPy0101/mitsubachi-ruby/pull/163) |
| mitsubachi-front | [AI監査 #104](https://github.com/ShioPy0101/mitsubachi-front/pull/104)、[Drive音声処理 #105](https://github.com/ShioPy0101/mitsubachi-front/pull/105)、[組織設定 #106](https://github.com/ShioPy0101/mitsubachi-front/pull/106)、[AI基盤設定 #102](https://github.com/ShioPy0101/mitsubachi-front/pull/102) |
| mitsubachi-go | [Gateway上限転送と監査 #15](https://github.com/ShioPy0101/mitsubachi-go/pull/15) |
| mitsubachi-ai-gateway | [本番Gateway上限 #13](https://github.com/ShioPy0101/mitsubachi-ai-gateway/pull/13) |

Railsは主スキーマを、Goは全体補正、ブラウザー処理のリース、Gateway上限の3テーブルを管理します。検証では新規の開発用DBを使用します。

兄弟配置以外では `.env.local` で `MITSUBACHI_GO_ROOT`、`MITSUBACHI_GATEWAY_ROOT` を指定します。既存の三つのリポジトリのパス指定も使えます。各サービスの対応ブランチを取得した後に実行します。

```bash
./lx doctor --ai
./lx setup --ai
./lx pm start --ai
./lx pm status --ai
./lx ai seed
./lx pm logs gateway --ai
./lx pm stop --ai
```

`lx ai seed` はRailsの既存モデルを使って、AI無効、音声素材管理、VAD、ブラウザ認識、クラウド認識、要約の組織と所属ユーザーをdevelopment DBに作成します。表示された `@example.test` のアドレスでログインし、Magic LinkをMailpitで開きます。各検証組織では通常のDriveへアップロードした音声を選択し、「AIで素材を整理」を実行します。`devkit-ai-full@example.test` の初期設定はブラウザVAD・ブラウザ文字起こし・Gemini補正です。Workers AI文字起こしは `devkit-ai-cloud@example.test` で検証できます。`devkit-ai-quota@example.test` では組織の利用上限でクラウド解析が拒否され、分割は実行できます。各検証組織は専用のAI利用ポリシーを使います。発話検出方式を含む音声分割の調整、文字起こし方式、上限はシステム管理の「AI利用ポリシー」で変更できます。

システム管理画面を検証する場合は、`./lx ai system-admin` で開発DBに
`devkit-ai-system-admin@example.test` を作成します。ログインリンクはMailpitに届きます。
`./lx ai accounts` を実行すると、作成済みのDevKit用アカウントのメールアドレス、システム管理権限、
主所属組織とアカウント・所属の状態を確認できます。

### ローカルPostgreSQLをDevKitで管理する場合

既定は従来どおり起動済みのPostgreSQLを利用します。DevKitに起動・停止を委ねる場合は、既存のDevKitプロセスを停止し、`config/local.yml` に以下を追加します。

```yaml
database:
  managed: true
```

`initdb` と `postgres` をPATHに通し、通常のOSユーザーで実行します。DevKitは自分の `runtime/postgres` に専用データディレクトリとUnixソケットを作成します。TCPは待ち受けません。通常の `setup` または `pm start` でDBを準備し、`pm stop` でDevKit管理のインスタンスを停止します。既存DBからのデータ移行は別作業です。

### Ruby の認可スキーマが異なるブランチを試す場合

`users.role` の enum を使う Ruby と、`users.system_admin` に移行した Ruby は開発DBを分けます。同じ開発DBで切り替えると、前者で enum の属性型が見つからなくなります。DevKit はその組み合わせを検出し、Rails のマイグレーションや AI シードを開始する前に停止します。

既存 DB が共有 PostgreSQL 上にある場合は、上記の `database.managed: true` で DevKit 専用 DB を作成できます。切り替える前にサービスを停止し、検証ブランチの `db/schema.rb` がそのブランチの内容になっていることを確認してください。既存 DB と既存のスキーマファイルは DevKit が自動で初期化し直すことはありません。

### MockとLive

既定のMockはキー不要で、Workers AIとGeminiへリクエストを送らず、Gatewayがサンプルの文字起こしと要約を返します。ローカルGatewayは `http://127.0.0.1:8787` です。

```bash
curl --fail http://127.0.0.1:8787/health
curl --fail -H 'Content-Type: application/json' \
  --data '{"transcription":"まもなく、1番線に東京行きの電車がまいります。"}' \
  http://127.0.0.1:8787/v1/summaries
```

Liveは既存のMockを停止してから起動します。外部通信と利用料金が発生するため、利用が承認された開発アカウントを使用します。

1. [Google AI Studio](https://aistudio.google.com/apikey) で開発用Geminiキーを取得します。GatewayリポジトリのGit管理外の `.dev.vars.live` に、`GEMINI_API_KEY` とローカルHTTP呼び出し用に生成した `DEVKIT_GATEWAY_TOKEN` を設定します。キーはフロントへ渡しません。
2. DevKitの `.env.local` に開発アカウントの `DEVKIT_CLOUDFLARE_ACCOUNT_ID` を設定します。バックグラウンドで起動するWranglerのため、GatewayリポジトリのGit管理外の `.env.wrangler.local` に、その開発アカウント専用の `CLOUDFLARE_API_TOKEN` を設定します。本番デプロイ用Token、mTLSの秘密鍵は使いません。
3. `AI_EXECUTION_MODE=live ./lx pm restart --ai` を実行し、`/health` が `live` を返すことを確認します。
4. `./lx ai seed` で `devkit-ai-full@example.test` を作成します。通常のDriveで音声をアップロードするか既存の音声を選択し、選択ツールバー、右クリック、または行の三点メニューから「AIで素材を整理」を実行します。 Drive上部の「AI素材アップロード」からは新しい音声を選び、アップロード後に自動で整理できます。
5. アップロード進捗と同じ位置で処理工程を確認し、生成先を開きます。組織で設定された処理方式で分割・文字起こし・補正を順に実行します。ブラウザ処理の途中でページを離れた場合は、Driveを再び開くと保存済みの区間から処理を続けます。各MP3のプレビューで補正後の文字起こしと概要を確認できます。システム管理の「ログ・利用状況」内にある「AI監査ログ」でジョブID、解析状態、GatewayのリクエストIDを確認できます。
6. 処理方式を変更する場合は、システム管理者で「AI利用ポリシー」を開いて編集します。組織詳細では所属ポリシーと通常アップロードの音声限定を変更できます。Gateway全体の上限はシステム管理の「AI基盤設定」で変更できます。Live起動時にGatewayが鉄道候補索引をDevKitのローカルD1に適用します。

Workers AIにはWranglerの開発アカウントのリモートBindingを利用します。本番のworkers.dev入口は送信元IPと本番専用Bearerで認証します。DevKitのHTTP入口はループバック上にあり、Liveでは開発用トークンを使用します。GeminiキーやローカルHTTPトークンはログ、コマンド引数、リポジトリへ出さないでください。
