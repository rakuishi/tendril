BUNDLE_ID := com.rakuishi.Tendril
XCODEBUILD := xcodebuild -project Tendril.xcodeproj -scheme Tendril -destination "platform=macOS,arch=$$(uname -m)" \
	-derivedDataPath .build/xcode -quiet
BUILT_APP := .build/xcode/Build/Products/Release/Tendril.app
APP := build/Tendril.app
# make install の入れ先
INSTALLED_APP := /Applications/Tendril.app

# _ で始まるものは、run と install から使う内部用
.PHONY: doctor test run install clean _build _quit

# 必要なもの（macOS、Xcode、git）と、任意の gh を確認する。何も変更しない
doctor:
	@scripts/doctor.sh

# リリースビルド。起動中の Tendril を壊さないよう、build/ へのコピーは終了させてから行う
_build:
	$(XCODEBUILD) -configuration Release build

# 自動テスト。アプリは起動せず、一時フォルダのリポジトリだけを使う
test:
	$(XCODEBUILD) test
	@echo "Tests passed"

# 起動中の Tendril を終了してから、ビルドしたものを開く。
# 終了しないと、open しても古いほうが前に出るだけになる
# touch は、Dock と Finder に古いアイコンが残らないようにするため（ditto は更新日時も写すので、変化に気づかれない）
run: _build _quit
	rm -rf "$(APP)"
	ditto "$(BUILT_APP)" "$(APP)"
	touch "$(APP)"
	open "$(APP)"

# ビルドしたものを /Applications に入れて開く
install: _build _quit
	rm -rf "$(INSTALLED_APP)"
	ditto "$(BUILT_APP)" "$(INSTALLED_APP)"
	touch "$(INSTALLED_APP)"
	open "$(INSTALLED_APP)"
	@echo "Installed $(INSTALLED_APP)"

# 起動中の Tendril を通常の終了で閉じ、終わるまで最大 10 秒待つ。
# Xcode から動かしているもの（末尾が .debug の別アプリ扱い）は閉じない
_quit:
	@running() { [ "$$(osascript -e 'application id "$(BUNDLE_ID)" is running' 2>/dev/null)" = true ]; }; \
	if running; then \
		osascript -e 'tell application id "$(BUNDLE_ID)" to quit'; \
		for i in $$(seq 50); do running || break; sleep 0.2; done; \
		if running; then echo "Tendril did not quit; quit it and try again" >&2; exit 1; fi; \
	fi

# build/ と、ビルドの途中結果（.build/）を消す
clean:
	rm -rf build .build
