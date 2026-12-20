package query

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"time"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/export"
)

// exportService：Host 渲染，Client 落盘（对应 exportMarkdown / exportJSON）。冲突检测在 Client 做，
// Host 提供"上次导出到这个目标时的哈希"并在 Client 确认之后更新导出台账。
type exportService struct{ *server }

// jsonChunkBytes 是 JSON 导出每条消息的大小上限（connect 缺省的消息上限远大于它）。
const jsonChunkBytes = 1 << 20

// exporter 按当前设置（记忆语言、主时区）构造导出器。
func (s exportService) exporter(ctx context.Context) (*export.Exporter, error) {
	snap, err := s.store.Settings(ctx)
	if err != nil {
		return nil, err
	}
	options := export.Options{Language: export.ParseLanguage(snap.Settings.MemoryLanguage), Logger: s.log}
	if zone := snap.Settings.PrimaryTimeZone; zone != "" {
		if loc, err := time.LoadLocation(zone); err == nil {
			options.Location = loc
		}
	}
	return export.New(s.store, options), nil
}

func (s exportService) ExportMarkdown(
	ctx context.Context, req *connect.Request[amaiv1.ExportMarkdownRequest], stream *connect.ServerStream[amaiv1.ExportMarkdownResponse],
) error {
	if err := s.owner(ctx); err != nil {
		return err
	}
	exporter, err := s.exporter(ctx)
	if err != nil {
		return s.fail("ExportMarkdown", err)
	}
	target := req.Msg.GetTarget()
	rendering, err := exporter.Render(ctx, target)
	if err != nil {
		return s.fail("ExportMarkdown", err)
	}
	for _, file := range rendering.Files {
		out := &amaiv1.ExportedFile{Path: file.Path, Data: file.Data, Sha256: file.SHA256}
		if target != "" {
			previous, err := s.store.ExportHash(ctx, domain.Owner(), target, file.Path)
			if err != nil {
				return s.fail("ExportMarkdown", err)
			}
			if previous != nil {
				out.PreviousSha256 = *previous
			}
		}
		if err := stream.Send(&amaiv1.ExportMarkdownResponse{Item: &amaiv1.ExportMarkdownResponse_File{File: out}}); err != nil {
			return err
		}
	}
	return stream.Send(&amaiv1.ExportMarkdownResponse{Item: &amaiv1.ExportMarkdownResponse_Summary{Summary: &amaiv1.MarkdownExportSummary{
		Files: int32(len(rendering.Files)), Memories: int32(rendering.Memories), Activities: int32(rendering.Activities),
		Notes: int32(rendering.Notes), SuppressedBlocks: append([]string(nil), rendering.SuppressedBlocks...),
	}}})
}

func validSHA256(value string) bool {
	raw, err := hex.DecodeString(value)
	return err == nil && len(raw) == sha256.Size && hex.EncodeToString(raw) == value
}

func (s exportService) ConfirmMarkdownExport(
	ctx context.Context, req *connect.Request[amaiv1.ConfirmMarkdownExportRequest],
) (*connect.Response[amaiv1.ConfirmMarkdownExportResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	target := req.Msg.GetTarget()
	if target == "" {
		return nil, invalid("target is required")
	}
	for _, f := range req.Msg.GetFiles() {
		if f.GetPath() == "" || !validSHA256(f.GetSha256()) {
			return nil, invalid("each file needs a path and a lowercase hex sha256")
		}
	}
	now := s.now()
	for _, f := range req.Msg.GetFiles() {
		if err := s.store.SetExportHash(ctx, target, f.GetPath(), f.GetSha256(), now); err != nil {
			return nil, s.fail("ConfirmMarkdownExport", err)
		}
	}
	return connectResponse(&amaiv1.ConfirmMarkdownExportResponse{}), nil
}

func (s exportService) ExportJSON(
	ctx context.Context, _ *connect.Request[amaiv1.ExportJSONRequest], stream *connect.ServerStream[amaiv1.ExportJSONResponse],
) error {
	if err := s.owner(ctx); err != nil {
		return err
	}
	exporter, err := s.exporter(ctx)
	if err != nil {
		return s.fail("ExportJSON", err)
	}
	now := s.now()
	data, err := exporter.RenderJSON(ctx, now)
	if err != nil {
		return s.fail("ExportJSON", err)
	}
	sum := sha256.Sum256(data)
	for offset := 0; offset == 0 || offset < len(data); offset += jsonChunkBytes {
		end := min(offset+jsonChunkBytes, len(data))
		msg := &amaiv1.ExportJSONResponse{Chunk: data[offset:end]}
		if offset == 0 {
			msg.FileName, msg.ExportTime = exporter.JSONFileName(now, 1), ts(now)
		}
		if end == len(data) {
			msg.Last, msg.Sha256 = true, hex.EncodeToString(sum[:])
		}
		if err := stream.Send(msg); err != nil {
			return err
		}
		if end == len(data) {
			break
		}
	}
	return nil
}
