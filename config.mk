NAME=keeper
VERSION=0.1

NIMOPTS=--path:src -d:BUILD=$(shell date -u +%Y%m%d).$(shell git rev-parse --short HEAD 2>/dev/null || echo src)
COMPILER=c

WINAPP=console

EXECNAME=keeper

RUNARGS=--help

NIMBLE=cligen parsetoml

ALLTARGETS=linux64

TYPE=static
