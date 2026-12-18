; Verify that `coro-split<reuse-storage>` lays out the suspend index and
; destroy-reachable frame fields in a canonical header prefix before
; resume-only fields, so coroutines with identical destroy logic but different
; resume-only state produce matching `.destroy` field offsets (enabling ICF).
;
; RUN: opt < %s -passes='cgscc(coro-split<reuse-storage>),simplifycfg,early-cse' -S | FileCheck %s

target datalayout = "e-m:e-p:64:64-i64:64-f80:128-n8:16:32:64-S128"

%promise = type { ptr }
%dtor_obj = type { i64 }

declare token @llvm.coro.id(i32, ptr, ptr, ptr)
declare ptr @llvm.coro.begin(token, ptr)
declare i32 @llvm.coro.size.i32()
declare token @llvm.coro.save(ptr)
declare i8 @llvm.coro.suspend(token, i1)
declare ptr @llvm.coro.free(token, ptr)
declare void @llvm.coro.end(ptr, i1, token)
declare void @llvm.lifetime.start.p0(ptr)
declare void @llvm.lifetime.end.p0(ptr)

declare ptr @malloc(i32)
declare void @free(ptr)
declare void @init_obj(ptr)
declare void @destroy_obj(ptr)
declare void @cleanup_ctx(ptr)
declare void @use_resume_only(ptr, i64, i32)

; Coroutine A: no extra resume-only spills or allocas.
define ptr @coro_a(ptr %ctx) presplitcoroutine {
entry:
  %p = alloca %promise, align 8
  %obj = alloca %dtor_obj, align 8
  %id = call token @llvm.coro.id(i32 0, ptr %p, ptr @coro_a, ptr null)
  %sz = call i32 @llvm.coro.size.i32()
  %alloc = call ptr @malloc(i32 %sz)
  %hdl = call ptr @llvm.coro.begin(token %id, ptr %alloc)

  %s0 = call token @llvm.coro.save(ptr null)
  %t0 = call i8 @llvm.coro.suspend(token %s0, i1 false)
  switch i8 %t0, label %suspend [
    i8 0, label %resume0
    i8 1, label %cleanup0
  ]

resume0:
  call void @llvm.lifetime.start.p0(ptr %obj)
  call void @init_obj(ptr %obj)
  %s1 = call token @llvm.coro.save(ptr null)
  %t1 = call i8 @llvm.coro.suspend(token %s1, i1 false)
  switch i8 %t1, label %suspend [
    i8 0, label %resume1
    i8 1, label %cleanup1
  ]

resume1:
  call void @destroy_obj(ptr %obj)
  call void @llvm.lifetime.end.p0(ptr %obj)
  br label %cleanup0

cleanup1:
  call void @destroy_obj(ptr %obj)
  call void @llvm.lifetime.end.p0(ptr %obj)
  call void @cleanup_ctx(ptr %ctx)
  br label %cleanup0

cleanup0:
  %mem = call ptr @llvm.coro.free(token %id, ptr %hdl)
  call void @free(ptr %mem)
  br label %suspend

suspend:
  call void @llvm.coro.end(ptr %hdl, i1 false, token none)
  ret ptr %hdl
}

; Coroutine B: identical destroy paths to `@coro_a`, plus extra resume-only
; allocas and spills of varying sizes/alignments.
define ptr @coro_b(ptr %ctx, i64 %extra64, i32 %extra32) presplitcoroutine {
entry:
  %p = alloca %promise, align 8
  %big_resume_only = alloca [64 x i8], align 16
  %obj = alloca %dtor_obj, align 8
  %id = call token @llvm.coro.id(i32 0, ptr %p, ptr @coro_b, ptr null)
  %sz = call i32 @llvm.coro.size.i32()
  %alloc = call ptr @malloc(i32 %sz)
  %hdl = call ptr @llvm.coro.begin(token %id, ptr %alloc)

  %s0 = call token @llvm.coro.save(ptr null)
  %t0 = call i8 @llvm.coro.suspend(token %s0, i1 false)
  switch i8 %t0, label %suspend [
    i8 0, label %resume0
    i8 1, label %cleanup0
  ]

resume0:
  call void @llvm.lifetime.start.p0(ptr %big_resume_only)
  call void @use_resume_only(ptr %big_resume_only, i64 %extra64, i32 %extra32)
  call void @llvm.lifetime.start.p0(ptr %obj)
  call void @init_obj(ptr %obj)
  %s1 = call token @llvm.coro.save(ptr null)
  %t1 = call i8 @llvm.coro.suspend(token %s1, i1 false)
  switch i8 %t1, label %suspend [
    i8 0, label %resume1
    i8 1, label %cleanup1
  ]

resume1:
  call void @use_resume_only(ptr %big_resume_only, i64 %extra64, i32 %extra32)
  call void @llvm.lifetime.end.p0(ptr %big_resume_only)
  call void @destroy_obj(ptr %obj)
  call void @llvm.lifetime.end.p0(ptr %obj)
  br label %cleanup0

cleanup1:
  call void @destroy_obj(ptr %obj)
  call void @llvm.lifetime.end.p0(ptr %obj)
  call void @cleanup_ctx(ptr %ctx)
  br label %cleanup0

cleanup0:
  %mem = call ptr @llvm.coro.free(token %id, ptr %hdl)
  call void @free(ptr %mem)
  br label %suspend

suspend:
  call void @llvm.coro.end(ptr %hdl, i1 false, token none)
  ret ptr %hdl
}

; Coroutine C/D: `coro.suspend` branched on via `icmp` + `br`, with cleanup
; instructions in the same block as `coro.end`.
define ptr @coro_icmp_a(ptr %ctx) presplitcoroutine {
entry:
  %p = alloca %promise, align 8
  %id = call token @llvm.coro.id(i32 0, ptr %p, ptr @coro_icmp_a, ptr null)
  %sz = call i32 @llvm.coro.size.i32()
  %alloc = call ptr @malloc(i32 %sz)
  %hdl = call ptr @llvm.coro.begin(token %id, ptr %alloc)

  %s0 = call token @llvm.coro.save(ptr null)
  %t0 = call i8 @llvm.coro.suspend(token %s0, i1 false)
  %is_destroy = icmp eq i8 %t0, 1
  br i1 %is_destroy, label %cleanup, label %not_destroy

not_destroy:
  %is_resume = icmp eq i8 %t0, 0
  br i1 %is_resume, label %resume0, label %suspend

resume0:
  %mem_r = call ptr @llvm.coro.free(token %id, ptr %hdl)
  call void @free(ptr %mem_r)
  br label %suspend

cleanup:
  call void @cleanup_ctx(ptr %ctx)
  %mem = call ptr @llvm.coro.free(token %id, ptr %hdl)
  call void @free(ptr %mem)
  br label %suspend

suspend:
  call void @llvm.coro.end(ptr %hdl, i1 false, token none)
  ret ptr %hdl
}

define ptr @coro_icmp_b(ptr %ctx, i64 %extra64, i32 %extra32) presplitcoroutine {
entry:
  %p = alloca %promise, align 8
  %big_resume_only = alloca [64 x i8], align 16
  %id = call token @llvm.coro.id(i32 0, ptr %p, ptr @coro_icmp_b, ptr null)
  %sz = call i32 @llvm.coro.size.i32()
  %alloc = call ptr @malloc(i32 %sz)
  %hdl = call ptr @llvm.coro.begin(token %id, ptr %alloc)

  %s0 = call token @llvm.coro.save(ptr null)
  %t0 = call i8 @llvm.coro.suspend(token %s0, i1 false)
  %is_destroy = icmp eq i8 %t0, 1
  br i1 %is_destroy, label %cleanup, label %not_destroy

not_destroy:
  %is_resume = icmp eq i8 %t0, 0
  br i1 %is_resume, label %resume0, label %suspend

resume0:
  call void @use_resume_only(ptr %big_resume_only, i64 %extra64, i32 %extra32)
  %mem_r = call ptr @llvm.coro.free(token %id, ptr %hdl)
  call void @free(ptr %mem_r)
  br label %suspend

cleanup:
  call void @cleanup_ctx(ptr %ctx)
  %mem = call ptr @llvm.coro.free(token %id, ptr %hdl)
  call void @free(ptr %mem)
  br label %suspend

suspend:
  call void @llvm.coro.end(ptr %hdl, i1 false, token none)
  ret ptr %hdl
}

; Both `@coro_a.destroy` and `@coro_b.destroy` must use identical offsets:
;   index @ 24, %obj @ 32, %ctx @ 40.
;
; CHECK-LABEL: define internal void @coro_a.destroy(ptr noundef nonnull align 8 dereferenceable(48) %hdl)
; CHECK-NEXT:  entry.destroy:
; CHECK-NEXT:    %obj.reload.addr = getelementptr inbounds i8, ptr %hdl, i64 32
; CHECK-NEXT:    %index.addr = getelementptr inbounds i8, ptr %hdl, i64 24
; CHECK-NEXT:    %index = load i8, ptr %index.addr, align 1
; CHECK:       cleanup1:
; CHECK-NEXT:    %ctx.reload.addr = getelementptr inbounds i8, ptr %hdl, i64 40
; CHECK-NEXT:    %ctx.reload = load ptr, ptr %ctx.reload.addr, align 8
; CHECK-NEXT:    call void @destroy_obj(ptr %obj.reload.addr)
; CHECK-NEXT:    call void @cleanup_ctx(ptr %ctx.reload)
;
; CHECK-LABEL: define internal void @coro_b.destroy(ptr noundef nonnull align 16 dereferenceable(128) %hdl)
; CHECK-NEXT:  entry.destroy:
; CHECK-NEXT:    %obj.reload.addr = getelementptr inbounds i8, ptr %hdl, i64 32
; CHECK-NEXT:    %index.addr = getelementptr inbounds i8, ptr %hdl, i64 24
; CHECK-NEXT:    %index = load i8, ptr %index.addr, align 1
; CHECK:       cleanup1:
; CHECK-NEXT:    %ctx.reload.addr = getelementptr inbounds i8, ptr %hdl, i64 40
; CHECK-NEXT:    %ctx.reload = load ptr, ptr %ctx.reload.addr, align 8
; CHECK-NEXT:    call void @destroy_obj(ptr %obj.reload.addr)
; CHECK-NEXT:    call void @cleanup_ctx(ptr %ctx.reload)
;
; Both `@coro_icmp_a.destroy` and `@coro_icmp_b.destroy` must load `%ctx` at
; offset 32 (after index @ 24).
;
; CHECK-LABEL: define internal void @coro_icmp_a.destroy(ptr noundef nonnull align 8 dereferenceable(40) %hdl)
; CHECK-NEXT:  entry.destroy:
; CHECK-NEXT:    %ctx.reload.addr = getelementptr inbounds i8, ptr %hdl, i64 32
; CHECK-NEXT:    %ctx.reload = load ptr, ptr %ctx.reload.addr, align 8
; CHECK-NEXT:    call void @cleanup_ctx(ptr %ctx.reload)
;
; CHECK-LABEL: define internal void @coro_icmp_b.destroy(ptr noundef nonnull align 16 dereferenceable(112) %hdl)
; CHECK-NEXT:  entry.destroy:
; CHECK-NEXT:    %ctx.reload.addr = getelementptr inbounds i8, ptr %hdl, i64 32
; CHECK-NEXT:    %ctx.reload = load ptr, ptr %ctx.reload.addr, align 8
; CHECK-NEXT:    call void @cleanup_ctx(ptr %ctx.reload)
