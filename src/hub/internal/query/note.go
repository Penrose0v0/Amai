package query

import (
	"context"

	"connectrpc.com/connect"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// noteService 对应 MemoryManagementEnvironment 的笔记部分。
type noteService struct{ *server }

func (s noteService) ListNotes(
	ctx context.Context, req *connect.Request[amaiv1.ListNotesRequest],
) (*connect.Response[amaiv1.ListNotesResponse], error) {
	p, err := s.principal(ctx)
	if err != nil {
		return nil, err
	}
	scope, err := noteScopeFromProto(req.Msg.GetScope())
	if err != nil {
		return nil, err
	}
	notes, err := s.store.Notes(ctx, p, scope)
	if err != nil {
		return nil, s.fail("ListNotes", err)
	}
	out := &amaiv1.ListNotesResponse{}
	for _, n := range notes {
		out.Notes = append(out.Notes, noteToProto(n))
	}
	return connectResponse(out), nil
}

func (s noteService) CreateNote(
	ctx context.Context, req *connect.Request[amaiv1.CreateNoteRequest],
) (*connect.Response[amaiv1.CreateNoteResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	scope, err := noteScopeFromProto(req.Msg.GetScope())
	if err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetPrivacyLevel(), "privacy_level")
	if err != nil {
		return nil, err
	}
	id, err := s.store.CreateNote(ctx, scope, req.Msg.GetBody(),
		&domain.PrivacyVerdict{Level: &level, Basis: domain.BasisUser}, store.NoteAuthorUser, s.now())
	if err != nil {
		return nil, s.fail("CreateNote", err)
	}
	return connectResponse(&amaiv1.CreateNoteResponse{Id: id}), nil
}

func (s noteService) UpdateNote(
	ctx context.Context, req *connect.Request[amaiv1.UpdateNoteRequest],
) (*connect.Response[amaiv1.UpdateNoteResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	if err := s.store.UpdateNote(ctx, req.Msg.GetId(), req.Msg.GetBody(), store.NoteAuthorUser, s.now()); err != nil {
		return nil, s.fail("UpdateNote", err)
	}
	return connectResponse(&amaiv1.UpdateNoteResponse{}), nil
}

func (s noteService) DeleteNote(
	ctx context.Context, req *connect.Request[amaiv1.DeleteNoteRequest],
) (*connect.Response[amaiv1.DeleteNoteResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	deleted, err := s.store.DeleteNote(ctx, req.Msg.GetId(), store.NoteAuthorUser)
	if err != nil {
		return nil, s.fail("DeleteNote", err)
	}
	return connectResponse(&amaiv1.DeleteNoteResponse{Deleted: deleted}), nil
}

func (s noteService) SetNotePrivacy(
	ctx context.Context, req *connect.Request[amaiv1.SetNotePrivacyRequest],
) (*connect.Response[amaiv1.SetNotePrivacyResponse], error) {
	if err := s.owner(ctx); err != nil {
		return nil, err
	}
	level, err := requireLevel(req.Msg.GetLevel(), "level")
	if err != nil {
		return nil, err
	}
	if err := s.store.SetNotePrivacy(ctx, req.Msg.GetId(), level); err != nil {
		return nil, s.fail("SetNotePrivacy", err)
	}
	return connectResponse(&amaiv1.SetNotePrivacyResponse{}), nil
}
