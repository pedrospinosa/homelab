# Forwards to ./hl, the real entry point (spec D8): `make` is not installed on
# the box. P selects the profile and has no default, like ./hl's -p.
#
#   make up P=test        same as ./hl -p test up

P ?=
VERBS := render lint up down verify e2e diff status

.PHONY: $(VERBS)
$(VERBS):
	./hl $(if $(P),-p $(P)) $@ $(ARGS)
