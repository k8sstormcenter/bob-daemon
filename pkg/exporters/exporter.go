package exporters

import (
	"github.com/k8sstormcenter/bob-daemon/pkg/hostfimsensor"
	"github.com/k8sstormcenter/bob-daemon/pkg/malwaremanager"
	"github.com/k8sstormcenter/bob-daemon/pkg/rulemanager/types"
)

// generic exporter interface
type Exporter interface {
	// SendRuleAlert sends an alert on failed rule to the exporter
	SendRuleAlert(failedRule types.RuleFailure)
	// SendMalwareAlert sends an alert on malware detection to the exporter.
	SendMalwareAlert(malwareResult malwaremanager.MalwareResult)
	// SendFimAlert sends an alert on FIM detection to the exporter.
	SendFimAlerts(fimEvents []hostfimsensor.FimEvent)
}

var _ Exporter = (*ExporterMock)(nil)

type ExporterMock struct{}

func (e *ExporterMock) SendRuleAlert(_ types.RuleFailure) {
}

func (e *ExporterMock) SendMalwareAlert(_ malwaremanager.MalwareResult) {
}

func (e *ExporterMock) SendFimAlerts(_ []hostfimsensor.FimEvent) {
}
