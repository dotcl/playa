# player — build / run
#   make build   デバッグビルド
#   make run     起動
#   make run ARGS=/path/to/movie.mp4   起動時にファイルを開く
#   make clean   bin/ obj/ を消す
#
# fasl 化は DotCL.Runtime の build target が in-process で行う(外部 lisp 不要)。

CONFIG ?= Debug
ARGS ?=

.PHONY: build run clean

build:
	dotnet build -c $(CONFIG)

run:
	dotnet run -c $(CONFIG) -- $(ARGS)

clean:
	rm -rf bin obj
