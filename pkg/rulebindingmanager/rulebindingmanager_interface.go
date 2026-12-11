package rulebindingmanager

import (
	"github.com/k8sstormcenter/bob-daemon/pkg/rulemanager/rulecreator"
	typesv1 "github.com/k8sstormcenter/bob-daemon/pkg/rulemanager/types/v1"
)

type RuleBindingCache interface {
	ListRulesForPod(namespace, name string) []typesv1.Rule
	AddNotifier(*chan RuleBindingNotify)
	GetRuleCreator() rulecreator.RuleCreator
	RefreshRuleBindingsRules()
}
