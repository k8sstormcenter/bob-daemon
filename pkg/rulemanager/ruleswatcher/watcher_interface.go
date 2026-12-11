package ruleswatcher

import (
	"context"

	"github.com/k8sstormcenter/bob-daemon/pkg/watcher"
)

type RulesWatcher interface {
	watcher.Adaptor
	InitialSync(ctx context.Context) error
}

type RulesWatcherCallback = func()
