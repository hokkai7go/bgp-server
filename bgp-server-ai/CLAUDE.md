# CLAUDE.md

RubyのBGP-4スピーカー。標準ライブラリだけで書く(gemを足すときは理由を説明して確認を取る)。

## コマンド

- テスト: `rake test`
- 起動: `bin/bgpd config/example.yml`
- 状態確認: `bin/bgpctl -s <control_socket> show neighbors | show rib detail`

## 方針

- RFCの章番号をコメントに残す(例: `# RFC 4271 6.8`)。仕様の根拠をたどれるようにするため
- FSM(`Session`)はソケットに触らず、時刻は引数で受け取る。新しいタイマーもこの形で足す
- UPDATEのエラーは、構造が壊れていれば `NotificationError`、中身だけなら `AttributeError`(RFC 7606 treat-as-withdraw)
- 機能を足したら、単体テストと `test/test_integration.rb` の複数ノード試験の両方を書く
- 残タスクと優先順位は `docs/HANDOFF.md`。終わったら更新する
- コメントとドキュメントは日本語
