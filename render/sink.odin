// The GS traffic sink: with the whole game native (PS_RENDER=native and
// PS_RENDER_NATIVE=all) nothing reads the GS path's picture, so the
// game's packet builders keep running but nothing they build is sent.
// The cut is the lowest layer that starts a DMA channel or waits for one:
// libdma's sends and syncs, libgraph's image upload, draw environment,
// path sync and path reset (initSystem's; the only direct VIF1 FIFO
// write), and prlib's MFIFO and VIF1 DMA queue. Every DMA start of the
// game goes through one of these (sceDmaSend/N are the only CHCR writers
// with STR set outside the library itself and prlib's MFIFO; the starts
// that seemed to come from Render, DrawCtrlMain and DrawMenderer are tail
// jumps to sceDmaSend in SendDisplayHeader, CreateMendererTexture and
// PrCreateAlphaModulation, and Append__10PrDmaQueue's restarts go through
// Start/Wait). Each sink returns what the original returns once its
// transfer is done and leaves in game RAM what the original leaves there
// (the MFIFO flag, the DMA queue's state and end tag); it touches no
// emulated register. PrWaitDmaFinish 0x1574b8 is not hooked (the
// recompiler splits it at its shared jr 0x1574f4, so its entry is no
// function entry); its callers left (InitializeVu1, InitializeEECore,
// DrawMenderer and the menderer image passes) find the channel idle and
// return after clearing its D_STAT bit. Off in gs and compare modes and
// for partial native scene lists: there the GS path's picture is used.
package render

import "core:fmt"
import cpu "ps:ps2/cpu"
import mem "ps:ps2/mem"

SCE_DMA_SEND :: 0x00159f48 // sceDmaSend(chan, tag): chain transfer start
SCE_DMA_SEND_N :: 0x0015a020 // sceDmaSendN(chan, addr, qwc): normal transfer start
SCE_DMA_SYNC :: 0x0015a498 // sceDmaSync(chan, mode, timeout): 0 once idle
SCE_GS_PUT_DRAW_ENV :: 0x00158120 // sceGsPutDrawEnv(giftag): sends the env, 0
SCE_GS_SYNC_PATH :: 0x001582a0 // sceGsSyncPath(mode, timeout): 0 once idle
SCE_GS_EXEC_LOAD_IMAGE :: 0x001588e0 // sceGsExecLoadImage(tp, src): upload, 0
PR_START_MFIFO :: 0x0014b458 // PrStartMfifo(): GIF MFIFO drain start
PR_STOP_MFIFO :: 0x0014b4e0 // PrStopMfifo(): end tag, wait, MFIFO off
PR_WAIT_MFIFO :: 0x0014b538 // PrWaitMfifo(): wait for the ring to drain
PR_SEND_MFIFO :: 0x0014b5a0 // PrSendMfifo(tag): scratchpad packet into the ring
PR_MFIFO_UNSENT :: 0x0014b638 // PrMfifoUnsentDataSize(): bytes still in the ring
PR_DMA_QUEUE_START :: 0x00155628 // PrDmaQueue::Start(): VIF1 chain start
PR_DMA_QUEUE_WAIT :: 0x00155760 // PrDmaQueue::Wait(): end tag, wait, stall off
SCE_GS_RESET_PATH :: 0x00157dc8 // sceGsResetPath(): VIF/GIF/VU1 reset, one qword of VIF1 codes into the VIF1 FIFO

// prlib's "MFIFO started" flag (PrStartMfifo sets it, PrStopMfifo clears
// it, PrWaitMfifo and PrStopMfifo test it), a word at gp - 0x7724.
MFIFO_ON_GP :: -0x7724

// PrDmaQueue: +0 the node array (0x80 bytes a node, its DMA tag at +0x20),
// +8 "started", +0xc the next node's index.
DMAQ_NODES :: 0x0
DMAQ_STARTED :: 0x8
DMAQ_INDEX :: 0xc
DMAQ_NODE_SIZE :: 0x80
DMAQ_TAG_ID :: 0x23 // the tag's ID/IRQ byte
DMAQ_TAG_ADDR :: 0x24
TAG_END :: 0x70 // DMA tag id end (written, then replaced)
TAG_CNT :: 0x50 // DMA tag id cnt: the node as Wait leaves it

sink: struct {
	on:    bool,
	calls: [enum {
		Dma_Send,
		Dma_Send_N,
		Load_Image,
		Draw_Env,
		Mfifo_Send,
		Queue_Start,
	}]int,
}

// -define:SINK=false builds the sink out (for an A/B of its pictures).
SINK :: #config(SINK, true)

// Whether the sink is on: the whole game native.
@(private)
sink_enabled :: proc() -> bool {
	return SINK && r.mode == .Native && r.native == {.Logos, .MemCheck, .Menu3D, .Intro3D, .Title, .Stage1}
}

register_sink_hooks :: proc() {
	if !sink_enabled() {return}
	sink.on = true
	hook_register(SCE_DMA_SEND, proc() {sink.calls[.Dma_Send] += 1})
	hook_register(SCE_DMA_SEND_N, proc() {sink.calls[.Dma_Send_N] += 1})
	hook_register(SCE_DMA_SYNC, proc() {set_v0(0)})
	hook_register(SCE_GS_PUT_DRAW_ENV, proc() {sink.calls[.Draw_Env] += 1; set_v0(0)})
	hook_register(SCE_GS_SYNC_PATH, proc() {set_v0(0)})
	hook_register(SCE_GS_EXEC_LOAD_IMAGE, proc() {sink.calls[.Load_Image] += 1; set_v0(0)})
	hook_register(PR_START_MFIFO, proc() {mem.wr32(gp_addr(MFIFO_ON_GP), 1)})
	hook_register(PR_STOP_MFIFO, proc() {mem.wr32(gp_addr(MFIFO_ON_GP), 0)})
	hook_register(PR_WAIT_MFIFO, proc() {})
	hook_register(PR_SEND_MFIFO, proc() {sink.calls[.Mfifo_Send] += 1})
	hook_register(PR_MFIFO_UNSENT, proc() {set_v0(0)})
	hook_register(PR_DMA_QUEUE_START, sink_queue_start)
	hook_register(PR_DMA_QUEUE_WAIT, sink_queue_wait)
	hook_register(SCE_GS_RESET_PATH, proc() {})
}

// PrDmaQueue::Start(this): the next node is 0 and the queue is started.
@(private)
sink_queue_start :: proc() {
	q := arg(0)
	sink.calls[.Queue_Start] += 1
	mem.wr32(q + DMAQ_INDEX, 0)
	mem.wr32(q + DMAQ_STARTED, 1)
}

// PrDmaQueue::Wait(this): the next node's tag becomes the chain's end
// (id end, then cnt once the chain is done, address 0) and the queue is
// stopped.
@(private)
sink_queue_wait :: proc() {
	q := arg(0)
	node := mem.rd32(q + DMAQ_NODES) + mem.rd32(q + DMAQ_INDEX) * DMAQ_NODE_SIZE
	mem.wr8(node + DMAQ_TAG_ID, TAG_END)
	mem.wr32(node + DMAQ_TAG_ADDR, 0)
	mem.wr8(node + DMAQ_TAG_ID, TAG_CNT)
	mem.wr32(q + DMAQ_STARTED, 0)
}

@(private)
set_v0 :: proc(v: u32) {cpu.reg(&cpu.state.r, 2).d[0] = u64(i64(i32(v)))}

@(private)
gp_addr :: proc(off: i32) -> u32 {return u32(i32(u32(cpu.reg(&cpu.state.r, 28).d[0])) + off)}

// The summary line at exit: what the game asked to send.
@(private)
sink_report :: proc() {
	if !sink.on {return}
	fmt.eprintfln("render: sink on; held back %v", sink.calls)
}
