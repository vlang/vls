// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 2a: file facts. The former line-based binding and scope collectors
// (collect_bindings_and_scopes, collect_struct_mut_fields,
// collect_parameter_and_receiver_bindings, collect_for_loop_mut_bindings,
// collect_if_mut_bindings, collect_goto_label_names) were replaced by the
// token-based FileFacts model in sem_file_facts.v; see Ferret's report section 5.
