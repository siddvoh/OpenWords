.PHONY: build test run start stop install update uninstall dmg clean

build:
	swift build --product openwords

test:
	swift run openwords-tests

run:
	./scripts/run.sh

start:
	./scripts/start-background.sh

stop:
	./scripts/stop.sh

install:
	./scripts/install.sh

update:
	./scripts/update.sh

uninstall:
	./scripts/uninstall.sh

dmg:
	./scripts/package-dmg.sh

clean:
	rm -rf .build logs dist
