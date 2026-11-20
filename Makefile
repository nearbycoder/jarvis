# Jarvis — common tasks. Run `make help`.
.PHONY: help bootstrap project open pi test-reverb mock selftest

SIM ?= iPhone 17

help:
	@echo "make bootstrap   Configure signing (team + bundle id) and generate the Xcode project"
	@echo "make project     Regenerate Jarvis.xcodeproj from project.yml (XcodeGen)"
	@echo "make open        Generate and open the project in Xcode"
	@echo "make pi          Rebuild the bundled Pi harness (PiRuntime → Jarvis/Resources/Pi)"
	@echo "make test-reverb Run ReverbKit unit tests (macOS)"
	@echo "make mock        Start the mock ChatGPT + MCP servers used by the self-test"
	@echo "make selftest    Build, install and run the in-app self-test on a simulator (SIM=\"$(SIM)\")"

bootstrap:
	@./scripts/bootstrap.sh

project:
	@command -v xcodegen >/dev/null || { echo "Install XcodeGen: brew install xcodegen"; exit 1; }
	@xcodegen generate

open: project
	@open Jarvis.xcodeproj

pi:
	@cd PiRuntime && npm ci && npm run build

test-reverb:
	@cd Packages/ReverbKit && swift test

mock:
	@node Tools/mock-server/mock.mjs

selftest: project
	@./scripts/selftest.sh "$(SIM)"
