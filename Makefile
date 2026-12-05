.PHONY: install uninstall where verify check

install:
	bash install.sh

uninstall:
	bash uninstall.sh

# Where did it decide to put things, and why?
where:
	bash install.sh --where

# Is the install this code, and is it where the session looks?
verify:
	bash install.sh --check

check:
	bash -n install.sh && bash -n uninstall.sh && echo "scripts: OK"
	node --check bin/hermes-ai-bridge.js && echo "bridge: OK"
