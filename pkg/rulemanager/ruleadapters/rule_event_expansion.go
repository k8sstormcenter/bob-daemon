package ruleadapters

import (
	"github.com/k8sstormcenter/bob-daemon/pkg/ebpf/events"
	"github.com/k8sstormcenter/bob-daemon/pkg/rulemanager/types"
)

type EventRuleAdapter interface {
	SetFailureMetadata(failure types.RuleFailure, enrichedEvent *events.EnrichedEvent, state map[string]any)
}
