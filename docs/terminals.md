# Terminals Workspace

Terminals の Workspace HTTP API と WebSocket をネイティブの SwiftTerm に接続する。参照仕様は `fuba/terminals` の `0ae43e7` に含まれる OAuth 接続ガイドと Workspace API。既存のローカル PTY と OpenSSH 接続も引き続き利用できる。

## 接続

「設定 → 接続 → Terminals にログイン…」で Terminals の HTTPS オリジンを入力する。システムブラウザで認証し、アクセスを許可すると API の接続先を取得する。接続パネルからサーバーに保持された端末を開き直し、シェル・SSH・tmux の端末を作成できる。

タブの×は WebSocket の切断。サーバーの端末は保持される。一覧の「サーバーの端末を終了…」を選ぶと DELETE を送信し、シェルと SSH を終了、tmux クライアントをデタッチする。別クライアントに操作が移った場合は状態を表示し、再接続は利用者の選択時に行う。

## 認証と通信

- HTTPS の OAuth discovery で入力した issuer との一致を検証する。認可・トークン交換先も同じ issuer に限定する。
- Authorization Code + PKCE S256。ランダムな state と verifier を作成し、OS が割り当てた IPv4 ループバックポートでコールバックを受ける。state、iss、パス、ポートを検証し、5分で認証待ちを終了する。
- アクセストークンと Workspace Cookie は Keychain に保存する。設定 JSON に保存するのは issuer と API のオリジン。再ログイン時は同じ API オリジンの Cookie を保持する。
- HTTPS と WebSocket は同じ認証情報と Origin を使う。HTTP リダイレクトを拒否し、OS 共通の Cookie ストアや URL キャッシュを利用しない。HTTP / WS の開発接続はループバックに限定する。
- screen を受信したらパーサーとサイズを初期化し、ready の後から入力する。バイナリ入力を64 KiB以内に分割し、送信順序を維持する。状態問い合わせへの応答はサーバーが担当する。

Terminals API にファイル転送エンドポイントがないため、この接続の画像・ファイル貼り付けはエラーを表示する。文字列の貼り付けと日本語 IME は端末入力として送信する。

## 検証（2026-12-01）

全41テストを、稼働中の OAuth discovery と専用の一時 Terminals hub / agent を使って実行した。実 PTY の日本語出力、サイズ変更、切断後の画面復元、4001での操作移動、削除、tmux 端末の再利用と削除後のセッション維持を確認した。既存の一時 OpenSSH サーバーによる統合テストも通過した。

OAuth は RFC の既知の PKCE ベクトル、state / issuer / 重複パラメーターの拒否、実ループバック HTTP コールバック、送信ヘッダー、Cookie 保持、リダイレクト拒否を検証した。macOS の実画面では URL 入力、システムブラウザの OAuth 許可画面までの遷移、キャンセル後のアプリ復帰を確認した。利用者の選択により実アカウントのアクセス許可とトークン発行は行っていない。

専用 hub の接続先は `TERMINALS_TEST_ORIGIN`、任意の稼働中 discovery の接続先は `TERMINALS_TEST_ISSUER` を指定して `scripts/test.sh` を実行する。指定しない場合は該当する実環境テストだけをスキップする。loopback 接続でも Origin のポートは hub の設定と一致させる。

依存の追加・更新はない。変更を直接レビューし、Keychain と認証ヘッダーの送信先、コールバック検証、端末削除のオリジン、ローカルとサーバー接続の入出力経路を確認した。
