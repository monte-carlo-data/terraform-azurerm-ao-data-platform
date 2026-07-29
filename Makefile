.PHONY: default validate test

default:
	@echo "Read the readme"

validate:
	# Validate TF configuration files and formatting. Used in CI pipeline.
	terraform init -backend=false
	terraform fmt -recursive -check -diff
	terraform validate

test:
	# Run variable-validation tests. Requires Terraform >= 1.7 for mock_provider.
	# tests/*.tftest.hcl exercise the input safety nets using mock_provider —
	# see the test file's preamble for the explicit scope and known coverage gaps.
	terraform init -backend=false
	terraform test
