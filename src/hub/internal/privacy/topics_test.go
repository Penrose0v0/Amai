package privacy

import (
	"errors"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

func TestParseOrderedTopics(t *testing.T) {
	got, err := ParseOrderedTopics(`{"levels":[0,2,1],"topics":["none","health, Finance","work"]}`, 3)
	if err != nil {
		t.Fatal(err)
	}
	want := []domain.Topics{0, domain.TopicsOf("health", "finance"), domain.TopicsOf("work")}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("item %d: %s, want %s", i, got[i], want[i])
		}
	}
	for output, want := range map[string]error{
		`{"topics":["work"]}`:                   ErrLengthMismatch,
		`{"levels":[0,1]}`:                      ErrUnparseable,
		`{"topics":["work","money"]}`:           ErrInvalidValue,
		`{"topics":["work",""]}`:                ErrInvalidValue,
		`{"topics":["work","none,health"]}`:     ErrInvalidValue,
		`{"topics":["work",3]}`:                 ErrInvalidValue,
		`The topics are {"topics":["work","a"]`: ErrUnparseable,
	} {
		if _, err := ParseOrderedTopics(output, 2); !errors.Is(err, want) {
			t.Errorf("%s: %v, want %v", output, err, want)
		}
	}
}

// 涉及某个人的内容（L1 及以上）不会没有类别。
func TestSettledTopics(t *testing.T) {
	if got := settledTopics(0, domain.Personal); got != domain.TopicGeneral {
		t.Errorf("L1 without topics: %s", got)
	}
	if got := settledTopics(0, domain.Shareable); got != 0 {
		t.Errorf("L0 without topics: %s", got)
	}
	if got := settledTopics(domain.TopicsOf("health"), domain.Sensitive); got != domain.TopicsOf("health") {
		t.Errorf("L2 health: %s", got)
	}
}

// 类别的判定不改变等级的标准：两者一起判定时，等级的定义原样在最前面。
func TestJointPromptKeepsTheLevelStandard(t *testing.T) {
	if !strings.HasPrefix(JointSystemPrompt(), strings.Join(StandardDefinitions(), "\n")+"\n") {
		t.Error("the level standard is not the unchanged start of the joint prompt")
	}
}
