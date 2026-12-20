package query

import (
	"context"
	"errors"
	"strings"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// evidenceService 对应 MemoryManagementEnvironment 的 evidence / describeEvidence。
type evidenceService struct{ *server }

// maxDescribeTargets 是一次 DescribeEvidence 最多描述的终点数。
const maxDescribeTargets = 500

func (s evidenceService) ListEvidence(
	ctx context.Context, req *connect.Request[amaiv1.ListEvidenceRequest],
) (*connect.Response[amaiv1.ListEvidenceResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	var ref store.DerivedRef
	var kind, id string
	switch v := req.Msg.GetSource().GetRef().(type) {
	case *amaiv1.DerivedRef_ActivityId:
		ref, kind, id = store.ActivityRef(v.ActivityId), "activity", v.ActivityId
	case *amaiv1.DerivedRef_MemoryId:
		ref, kind, id = store.MemoryRef(v.MemoryId), "memory", v.MemoryId
	}
	if id == "" {
		return nil, invalid("source must name an activity or a memory")
	}
	list, err := s.store.Evidence(ctx, p, ref)
	if err := s.readOne("ListEvidence", kind, id, list != nil, err); err != nil {
		return nil, err
	}
	out := &amaiv1.ListEvidenceResponse{Links: linksToProto(list.Links)}
	if list.HiddenCount != nil {
		n := int32(*list.HiddenCount)
		out.HiddenCount = &n
	}
	return connectResponse(out), nil
}

func (s evidenceService) DescribeEvidence(
	ctx context.Context, req *connect.Request[amaiv1.DescribeEvidenceRequest],
) (*connect.Response[amaiv1.DescribeEvidenceResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	if len(req.Msg.GetTargets()) > maxDescribeTargets {
		return nil, invalid("too many targets")
	}
	out := &amaiv1.DescribeEvidenceResponse{}
	for _, t := range req.Msg.GetTargets() {
		target, err := targetFromProto(t)
		if err != nil {
			return nil, err
		}
		description, err := s.describe(ctx, p, target)
		if err != nil {
			return nil, s.fail("DescribeEvidence", err)
		}
		out.Items = append(out.Items, &amaiv1.DescribedEvidence{Target: targetToProto(target), Description: description})
	}
	return connectResponse(out), nil
}

// describe 把一条证据的终点读成界面能显示的样子；终点不存在或读不到时返回 nil。对应 describeEvidence 的三个分支。
func (s evidenceService) describe(ctx context.Context, p domain.Principal, target store.EvidenceTarget) (*amaiv1.EvidenceDescription, error) {
	var description *amaiv1.EvidenceDescription
	var err error
	switch target.Kind() {
	case "activity":
		var record *store.ActivityRecord
		if record, err = s.store.Activity(ctx, p, target.StorageID()); err == nil && record != nil {
			description = &amaiv1.EvidenceDescription{Description: &amaiv1.EvidenceDescription_Activity{Activity: activityToProto(*record)}}
		}
	case "observation":
		var detail *store.ObservationDetail
		if detail, err = s.store.Observation(ctx, p, target.StorageID()); err == nil && detail != nil {
			description = &amaiv1.EvidenceDescription{Description: &amaiv1.EvidenceDescription_Observation{
				Observation: observationEvidence(*detail),
			}}
		}
	default:
		id, _ := target.BlockID()
		var block *store.BlockEvidence
		if block, err = s.store.BlockEvidenceOf(ctx, p, id); err == nil && block != nil {
			description = &amaiv1.EvidenceDescription{Description: &amaiv1.EvidenceDescription_Block{Block: blockEvidenceToProto(*block)}}
		}
	}
	// 读不到（没有授权）与不存在一样：不设置描述。
	if errors.Is(err, domain.ErrAccessDenied) {
		return nil, nil
	}
	return description, err
}

// observationEvidence 与 Swift 的 describeEvidence(.observation) 相同：前三个内容块（没有文字识别的内容块时用辅助功能的），
// 以 " · " 连接；应用名缺失时用 bundle id。
func observationEvidence(d store.ObservationDetail) *amaiv1.ObservationEvidence {
	blocks := d.Blocks
	if len(blocks) == 0 {
		blocks = d.AXBlocks
	}
	lines := make([]string, 0, 3)
	for i, b := range blocks {
		if i == 3 {
			break
		}
		lines = append(lines, b.Text)
	}
	app := d.AppName
	if app == nil {
		app = d.BundleID
	}
	return &amaiv1.ObservationEvidence{
		Id: d.ID, WallTime: ts(d.WallTime), AppName: app, WindowTitle: d.WindowTitle, Excerpt: strings.Join(lines, " · "),
	}
}
