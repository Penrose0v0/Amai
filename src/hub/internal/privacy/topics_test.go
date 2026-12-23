package privacy

import (
	"errors"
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
