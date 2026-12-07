# 駒澤生のみかた — ネイティブ版（Capacitor）準備フォルダ

上智のネイティブ土台（Yotuya リポジトリの `native/`、2026-12-06 時点）を
駒澤向けに複製したもの。Web版は試作用のみで、リリースはストアアプリ
（App Store / Google Play）という方針は上智と同じ。

> **appId = `com.komazawa.mikata` は確定済み**（ユーザー決定 2026-12-07）。
> Sign in with Apple の Services ID `com.komazawa.mikata.service` が
> すでにその形で作ってあるため（2026-12-06 作成）。この ID で Apple
> App ID を作る。

## 現在の状態（2026-12-07 時点）

- Capacitor **8.6.3**（@capacitor/core / ios / android / cli）+ TypeScript
- プラグインは上智と同一：`@capacitor-firebase/authentication` 8.7.0、
  `@capacitor/push-notifications` 8.1.3、`@capacitor/local-notifications` 8.3.1、
  `@capacitor-community/background-geolocation` 1.3.2
- Web資産は master10（本番 #30、sw.js VERSION b7b8d1868d）と同期する前提。
  ネイティブ用 JS（`isNativeApp` 分岐、ネイティブ Google/Apple 認証、
  プッシュトークン保存、セーフエリア／ピンチズーム）は master2 で移植済み
- **プッシュ通知は全大学で実装しない**（ユーザー決定 2026-12-07）。
  そのため App.entitlements に `aps-environment` は入れない
  （上智本番の entitlements と同一＝applesignin のみ。青学でプッシュ
  entitlements が署名を壊した教訓による）
- アカウント登録・支払い・署名・Mac が要るビルドはまだ一切やっていない

## フォルダ構成

```
native/
├─ package.json / package-lock.json   Capacitor 8.6.3（上智と同一バージョン）
├─ capacitor.config.ts                appId / appName / webDir の設定
├─ sync-www.sh                        マスター → www/ へのコピースクリプト
├─ ci/                                CIビルドのドラフト（ios-build.yml / android-build.yml / ios-release.yml）
├─ www/                               Web資産の置き場（生成物・手で編集しない）
├─ android/                           Android プロジェクト
└─ ios/                               iOS プロジェクト
```

## www/ の中身と更新方法

マスター（`../index.html` ほか）が更新されたら、ここで2コマンド：

```sh
./sync-www.sh     # ../ から資産を www/ にコピーし直す
npx cap sync      # www/ を android/ ios/ の各プロジェクトへ反映
```

`sync-www.sh` がコピーする資産（KOMAZAWA リポジトリのルート＝master10）：

- `../index.html`、`../courses-light.js`、`../terms.html`、`../privacy.html`
- `../icons/icon-{192,512,180}.png`

### あえて入れていないもの

- **`sw.js`**：Capacitor 内では Service Worker は使わない。入れると古い
  キャッシュが残る事故の元になるので除外。
- **`manifest.webmanifest`**：PWA 用マニフェストはネイティブシェルでは
  無視されるため除外。
- **スプラッシュ画像**：Webのスプラッシュは index.html 内の base64 画像。
  ネイティブ起動画面の原画は `assets/splash.jpg`（駒澤キャンパスの
  ラインアート、紫 #462B73）に置いてあり、`@capacitor/assets` で生成する。

### `courses-light.js` について

駒澤のシラバス 8,540 件はこの別ファイルに入っていて index.html が
読み込む（青学のようにインラインではない）。www/ に入れないと時間割が
空になるため、必ず同梱する。

## 起動スプラッシュ／アイコン

- `assets/icon.png`（1024×1024）：承認済みスプラッシュ原画
  （`splash-20261207/komazawa-splash-2732.png`、紫地に白ラインアート＋
  MIKATAロゴ）を 1024 に縮小したもの。リポジトリルートの
  `icons/icon-{180,192,512}.png` も同じ原画から生成。
- `assets/splash.jpg`：承認済みスプラッシュ原画（942×2048、紫地に
  駒澤キャンパスのラインアート＋MIKATAロゴ右下）。LaunchScreen の
  背景色も #462B73 にしてある。
- 生成は `@capacitor/assets`（`npm ci` 後に下記で再生成できる）：
  `node node_modules/@capacitor/assets/bin/capacitor-assets generate`
- iOS の Default@1x/2x/3x（明暗）はツール生成後に縦長サイズ
  （414×896 / 828×1792 / 1242×2688）で作り直してある（上智と同じ）。
  dark 版は light と同一。`splash-2732x2732*.png` 3件は上智と同じ
  白の無参照ファイル。

## プレースホルダの決定事項（未確定・要確認）

- **`ios/App/App/GoogleService-Info.plist` は本物を配置済み**
  （2026-12-07 14:40 JST、Firebase コンソールで iOS アプリ
  `com.komazawa.mikata` を登録してダウンロードした実ファイル。
  GOOGLE_APP_ID `1:74372831882:ios:11ab78c1ccf4c141e1eb73`、
  PROJECT_ID / BUNDLE_ID / GCM_SENDER_ID を plistlib で検証済み、
  プレースホルダ 0 件）。Info.plist の `CFBundleURLSchemes` も本物の
  REVERSED_CLIENT_ID 1件だけに差し替え済み（XML 解析＋1件一致を検証済み —
  法政・青学と同じ直し）。
- **Android の `google-services.json` は未配置**（上智のリポジトリにも無い）。
  Android 側の Firebase 連携が必要になった段で Firebase コンソールから
  取得して `android/app/` に置くこと。
- **プロビジョニングプロファイル名 `Komazawa App Store` は仮**。Apple Developer
  ポータルで App Store 用プロファイルを作り、名前が違えば
  `ios-release.yml` と `project.pbxproj` の両方を合わせること。
- **Xcode の共有スキーム "App"**：Capacitor 生成のスキームは通常共有済み
  だが、CI の `xcodebuild -list` で "App" が出なければ、Xcode で一度開いて
  スキームを Shared にし、`ios/App/App.xcodeproj/xcshareddata/` をコミット
  すること（この土台には xcshareddata が無い）。

## バックグラウンド位置情報

上智と同一の設定を適用済み（`@capacitor-community/background-geolocation` 1.3.2）。

- iOS `Info.plist`：位置情報の利用目的文言（日本語）＋ `UIBackgroundModes`
  `[location, remote-notification]`
- Android `AndroidManifest.xml`：`ACCESS_FINE_LOCATION` /
  `ACCESS_BACKGROUND_LOCATION` / `FOREGROUND_SERVICE_LOCATION` /
  `POST_NOTIFICATIONS` ほか
- 座標そのものは保存も送信もしない（端末内で距離判定にだけ使う）。
  駒澤のキャンパスは駒沢・深沢・玉川。per-course キャンパス判定
  （GEO_FAC_CAMPUS）は Web版でも未適用（キャンパスデータ待ち）。

## 提出可能ビルドまでのチェックリスト

### ユーザー／チームが必要なもの

- [ ] **Apple Developer Program 登録**：年 **¥12,800**（提出の段で支払う。
      Hyuhyu のアカウントで登録済みのはず — 未確認なら確認）
- [ ] **App ID の作成**：Apple Developer ポータルで bundle ID
      `com.komazawa.mikata` の App ID を作成（Sign in with Apple 対応）。
      Services ID `com.komazawa.mikata.service` は作成済み
      （2026-12-06）。新しい Sign in with Apple キーは作れない（上限到達）
      ので、上智のキー（Key ID `NRHFRQUH4`、Team `58RP7QNSTN`、.p8 は
      Hyuhyu 持ち）を流用する。Firebase の Apple プロバイダーは有効化済み
      （2026-12-06）
- [ ] **GoogleService-Info.plist の本物**：Firebase コンソールから取得して上書き
- [ ] **署名まわりの用意**：Apple 証明書＋プロビジョニングプロファイル
      （`Komazawa App Store`）、GitHub Secrets への登録
      （`BUILD_CERTIFICATE_BASE64` / `P12_PASSWORD` /
      `BUILD_PROVISION_PROFILE_BASE64` / `KEYCHAIN_PASSWORD`、
      TestFlight 自動アップロード用に任意で `ASC_KEY_ID` / `ASC_ISSUER_ID` /
      `ASC_API_KEY_BASE64`）。`ci/ios-release.yml` 参照
- [ ] **App Store Connect のアプリ作成**：bundle ID `com.komazawa.mikata` で
      アプリを作成（TestFlight へ上げる段）
- [ ] **CI 初回実行**：`.github/workflows/ios-build.yml` を手動実行し、署名なし
      コンパイルが通ることを確認（共有スキーム "App" の有無もこのとき確認）
- [ ] **実機テスト**：ユーザーの iPhone で、ログイン（Google は確認済み・
      Apple は未検証）・キャンパス到着検知・権限ダイアログを確認
- [ ] **審査まわりの素材**：プライバシーポリシーの公開、バックグラウンド
      位置情報の正当化メモ

### コード側で残っているもの

- [ ] **`useLegacyBridge` の要否**を実機で検証（community プラグイン README の案内）
- [ ] 必要なら `index.html` の `sw.js` 登録を Capacitor 環境ではスキップする分岐
      （マスター側。実機コンソールで問題になった場合のみ）

## やっていないこと（この準備の範囲外）

- どちらのプラットフォームも実ビルド（Android は SDK、iOS は Mac が要る。
  CI ドラフトは作成済みだが未実行）
- 署名・証明書・ストア申請の一切
- マスター `../index.html` への変更（一切触っていない）
