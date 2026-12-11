package cache

import (
	"time"

	mapset "github.com/deckarep/golang-set/v2"
	"github.com/goradd/maps"
	"github.com/hashicorp/golang-lru/v2/expirable"
	"github.com/k8sstormcenter/bob-daemon/pkg/rulemanager/rulecreator"
	rulemanagertypesv1 "github.com/k8sstormcenter/bob-daemon/pkg/rulemanager/types/v1"
	"github.com/kubescape/k8s-interface/k8sinterface"
)

func NewCacheMock(nodeName string) *RBCache {
	c := &RBCache{
		nodeName:          nodeName,
		allPods:           mapset.NewSet[string](),
		k8sClient:         k8sinterface.NewKubernetesApiMock(),
		ruleCreator:       &rulecreator.RuleCreatorMock{},
		podToRBNames:      maps.SafeMap[string, mapset.Set[string]]{},
		rbNameToPods:      maps.SafeMap[string, mapset.Set[string]]{},
		rulesForPod:       expirable.NewLRU[string, []rulemanagertypesv1.Rule](1000, nil, 60*time.Second),
		notificationQueue: make(chan pendingNotification, 10000),
	}
	go c.processNotifications()
	return c
}
