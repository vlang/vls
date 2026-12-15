// Copyright (c) 2026 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Batch metadata, never source buffers. Each worker reads one file at a
// time and only the coordinator publishes entries or updates walk statistics.
const outline_batch_size = 16

struct OutlineInput {
	uri  string
	path string
	size u64
}

struct OutlineOutput {
	uri   string
	entry ?IndexEntry
}

struct OutlinePool {
mut:
	tasks     chan []OutlineInput
	results   chan []OutlineOutput
	workers   []thread
	pending   []OutlineInput
	in_flight int
}

fn (mut pool OutlinePool) start(count int, encoding PositionEncoding) {
	pool.tasks = chan []OutlineInput{cap: count}
	pool.results = chan []OutlineOutput{cap: count}
	for _ in 0 .. count {
		pool.workers << spawn outline_worker(pool.tasks, pool.results, encoding)
	}
}

fn outline_worker(tasks chan []OutlineInput, results chan []OutlineOutput, encoding PositionEncoding) {
	for {
		batch := <-tasks or { return }
		mut answers := []OutlineOutput{cap: batch.len}
		for task in batch {
			content := source_index_read_exact(task.path, task.size) or {
				answers << OutlineOutput{ uri: task.uri }
				continue
			}
			answers << OutlineOutput{ uri: task.uri, entry: build_outline_entry(content, encoding, content.hash()) }
		}
		results <- answers
	}
}

fn (mut pool OutlinePool) receive(mut result IndexRefreshResult, mut entries map[string]IndexEntry) {
	answers := <-pool.results or { return }
	pool.in_flight--
	for answer in answers {
		if entry := answer.entry {
			entries[answer.uri] = entry
			result.reindexed++
		} else {
			result.skipped << answer.uri
		}
	}
}

fn (mut pool OutlinePool) submit(mut result IndexRefreshResult, mut entries map[string]IndexEntry) {
	if pool.in_flight >= pool.workers.len * 2 {
		pool.receive(mut result, mut entries)
	}
	pool.tasks <- pool.pending
	pool.pending = []OutlineInput{cap: outline_batch_size}
	pool.in_flight++
}

fn (mut pool OutlinePool) finish(mut result IndexRefreshResult, mut entries map[string]IndexEntry) {
	if pool.workers.len == 0 { return }
	if pool.pending.len > 0 { pool.submit(mut result, mut entries) }
	for pool.in_flight > 0 {
		pool.receive(mut result, mut entries)
	}
	pool.tasks.close()
	pool.workers.wait()
	pool.results.close()
}
