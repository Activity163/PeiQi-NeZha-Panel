package rpc

import (
	"context"
	"io"

	"github.com/nezhahq/nezha/proto"
	"google.golang.org/grpc/metadata"
)

// serveNATTaskStream is a recording Agent task stream used by dispatch tests.
type serveNATTaskStream struct {
	onSend func(*proto.Task) error
	sent   []*proto.Task
}

func (stream *serveNATTaskStream) Send(task *proto.Task) error {
	stream.sent = append(stream.sent, task)
	if stream.onSend != nil {
		return stream.onSend(task)
	}
	return nil
}
func (*serveNATTaskStream) Recv() (*proto.TaskResult, error) { return nil, io.EOF }
func (*serveNATTaskStream) SetHeader(metadata.MD) error      { return nil }
func (*serveNATTaskStream) SendHeader(metadata.MD) error     { return nil }
func (*serveNATTaskStream) SetTrailer(metadata.MD)           {}
func (*serveNATTaskStream) Context() context.Context         { return context.Background() }
func (*serveNATTaskStream) SendMsg(any) error                { return nil }
func (*serveNATTaskStream) RecvMsg(any) error                { return io.EOF }

var _ proto.NezhaService_RequestTaskServer = (*serveNATTaskStream)(nil)
