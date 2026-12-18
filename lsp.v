// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

import json2

// Request represents an LSP request sent from the client.
struct Request {
	id      int
	method  string
	jsonrpc string
	params  string // raw JSON for method-specific params
}

// RequestBody decodes an inbound message WITHOUT the `id` field. json2 aborts
// the entire decode if a string id lands in an int field, so the id is parsed
// separately (see extract_raw_id / raw_id_to_int) and this struct captures only
// the id-independent members.
struct RequestBody {
	method  string
	jsonrpc string
	params  string // raw JSON for method-specific params
}

// Position represents a position in a text document (zero-based line and character).
struct Position {
	line int
	char int @[json: 'character']
}

// TextDocumentIdentifier identifies a text document by its URI.
struct TextDocumentIdentifier {
	uri string
}

// Params contains parameters for various LSP requests.
struct Params {
	content_changes []ContentChange @[json: 'contentChanges']
	position        Position
	range           LSPRange
	text_document   TextDocumentIdentifier @[json: 'textDocument']
	new_name        string                 @[json: 'newName']
}

// Optional JSON integers use i64 because V3 emits a generic option ABI for struct fields, while
// json2 specializes ?int during reflection. JSON and LSP integers have no wire-level width.
// ContentChange represents a change to a document's content.
struct ContentChange {
	text         string
	range        ?LSPRange
	range_length ?i64 @[json: 'rangeLength']
}

// Response represents an LSP response sent to the client.
struct Response {
	id      int
	result  ResponseResult
	jsonrpc string = '2.0'
}

// ResponseError represents the JSON-RPC error payload.
struct ResponseError {
	code    int
	message string
}

// ErrorResponse represents an LSP/JSON-RPC error response.
struct ErrorResponse {
	id      int
	error   ResponseError
	jsonrpc string = '2.0'
}

// JSON-RPC error codes.
const jsonrpc_err_parse_error = -32700
const jsonrpc_err_invalid_request = -32600
const jsonrpc_err_method_not_found = -32601
const jsonrpc_err_invalid_params = -32602
const jsonrpc_err_internal_error = -32603
// LSP-specific error codes.
const jsonrpc_err_server_not_initialized = -32002
const jsonrpc_err_request_cancelled = -32800
const jsonrpc_err_request_failed = -32803

// A Location represents a specific location in a file.
struct Location {
	uri   string
	range LSPRange
}

type ResponseResult = string
	| []Detail
	| CompletionList
	| Capabilities
	| SignatureHelp
	| Location
	| Hover
	| []Location
	| WorkspaceEdit
	| []TextEdit
	| []DocumentSymbol
	| []InlayHint
	| []CodeAction
	| []WorkspaceSymbol
	| PrepareRenameResult
	| SemanticTokens
	| []FoldingRange
	| []CallHierarchyItem
	| []CallHierarchyIncomingCall
	| []CallHierarchyOutgoingCall
	| []DocumentHighlight
	| []SelectionRange
	| []CodeLens
	| []DocumentLink
	| WorkspaceDiagnosticResult
	| CodeLens
	| []InlineValueText
	| LinkedEditingRanges
	| DocumentDiagnosticReport
	| SemanticTokensDelta
	| Detail
	| WorkspaceSymbol
	| InlayHint
	| []PresentationInlineCompletionItem
	| []PresentationInlineValue

// WorkspaceSymbol represents a symbol found across the workspace.
struct WorkspaceSymbol {
	name           string
	kind           int
	tags           ?[]int  @[json: 'tags']
	container_name ?string @[json: 'containerName']
	location       Location
}

// PrepareRenameResult is returned by textDocument/prepareRename to indicate the
// range and placeholder text for an upcoming rename operation.
struct PrepareRenameResult {
	range       LSPRange
	placeholder string
}

// DocumentSymbol represents a symbol in a document (e.g., function, class).
struct DocumentSymbol {
	name            string
	kind            int
	tags            ?[]int @[json: 'tags']
	range           LSPRange
	selection_range LSPRange @[json: 'selectionRange']
mut:
	children []DocumentSymbol
}

// LSP SymbolKind constants (see https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/#symbolKind)
const sym_kind_class = 5
const sym_kind_method = 6
const sym_kind_field = 8
const sym_kind_enum = 10
const sym_kind_interface = 11
const sym_kind_function = 12
const sym_kind_constant = 14
const sym_kind_enum_member = 22
const sym_kind_struct = 23

// LSP CodeActionKind constants
const code_action_kind_quickfix = 'quickfix'
const code_action_kind_refactor = 'refactor.rewrite'
const code_action_kind_source_organize_imports = 'source.organizeImports'

// Notification represents an LSP notification sent to the client.
struct Notification {
	method  string
	params  PublishDiagnosticsParams
	jsonrpc string = '2.0'
}

// PublishDiagnosticsParams contains diagnostics for a document.
struct PublishDiagnosticsParams {
	uri         string
	version     ?i64
	diagnostics []LSPDiagnostic
}

// LSPDiagnostic represents a diagnostic, such as a compiler error or warning.
struct LSPDiagnostic {
	range               LSPRange
	message             string
	severity            int
	source              ?string                         @[json: 'source'] // diagnostic source identifier, e.g. 'vlang'
	code                ?string                         @[json: 'code']   // optional diagnostic code, e.g. 'unused_variable'
	code_description    ?CodeDescription                @[json: 'codeDescription']
	tags                ?[]int                          @[json: 'tags'] // 1 = unnecessary, 2 = deprecated
	related_information ?[]DiagnosticRelatedInformation @[json: 'relatedInformation']
}

struct DiagnosticRelatedInformation {
	location Location
	message  string
}

struct CodeDescription {
	href string
}

// LSPRange represents a range in a text document.
struct LSPRange {
	start Position
	end   Position
}

// DocumentDiagnosticParams holds the parameters of textDocument/diagnostic, the
// LSP 3.17 pull-diagnostics request. A client sends the resultId it holds for
// the document, so the server can answer only what changed since.
struct DocumentDiagnosticParams {
	text_document      TextDocumentIdentifier @[json: 'textDocument']
	identifier         ?string
	previous_result_id ?string @[json: 'previousResultId']
}

// FullDocumentDiagnosticReport answers a pull with the whole item list and the
// resultId the client holds for its next pull.
struct FullDocumentDiagnosticReport {
	kind      string = 'full'
	result_id ?string @[json: 'resultId']
	items     []LSPDiagnostic
}

// UnchangedDocumentDiagnosticReport answers a pull whose previousResultId still
// describes the document. It carries no items, so the client keeps the markers
// it already shows.
struct UnchangedDocumentDiagnosticReport {
	kind      string = 'unchanged'
	result_id string @[json: 'resultId']
}

// DocumentDiagnosticReport is the result of textDocument/diagnostic.
type DocumentDiagnosticReport = FullDocumentDiagnosticReport
	| UnchangedDocumentDiagnosticReport

// PreviousResultId is one held workspace result: the document it describes and
// the id the client already holds. LSP sends these as an array, including an
// empty array when the client holds nothing.
struct PreviousResultId {
	uri   string
	value string
}

// WorkspaceDiagnosticParams is textDocument/diagnostic's whole-workspace
// sibling: the identifiers whose documents the client wants, and the ids it
// already holds for each, so an unchanged document is answered with nothing.
struct WorkspaceDiagnosticParams {
	identifier          string
	previous_result_ids []PreviousResultId @[json: 'previousResultIds']
}

// WorkspaceDocumentReport is one document's answer inside a workspace report.
struct WorkspaceDocumentReport {
	uri       string
	kind      string = 'full'
	version   ?i64
	result_id ?string @[json: 'resultId']
	items     []LSPDiagnostic
}

// WorkspaceUnchangedReport is a document whose id the client already holds.
struct WorkspaceUnchangedReport {
	uri       string
	kind      string = 'unchanged'
	version   ?i64   @[json: 'version']
	result_id string @[json: 'resultId']
}

// WorkspaceDiagnosticReport is the result of workspace/diagnostic.
type WorkspaceDiagnosticReport = WorkspaceDocumentReport | WorkspaceUnchangedReport

// WorkspaceDiagnosticResult is the wire shape of a workspace/diagnostic
// answer (LSP 3.17): an object with an `items` array, not a bare array.
struct WorkspaceDiagnosticResult {
	items []WorkspaceDiagnosticReport
}

// Detail represents a completion or symbol detail item.
struct Detail {
	kind               int    // The type of item (e.g., Method, Function, Field)
	label              string // The name of the completion item
	detail             string // Additional info like the function signature or return type
	declaration        string // Full fn declaration, e.g. "fn greet(name string) string"
	documentation      string // The documentation for the item
	sort_text          ?string @[json: 'sortText']   // sort key, defaults to label
	filter_text        ?string @[json: 'filterText'] // filter key, defaults to label
	insert_text        ?string @[json: 'insertText']
	insert_text_format ?i64    @[json: 'insertTextFormat'] // 1 for PlainText, 2 for Snippet
	tags               ?[]int  @[json: 'tags']             // 1 = deprecated
	deprecated         ?bool   @[json: 'deprecated']       // legacy deprecated flag
	// edits applied when the item is accepted, e.g. the `import` line of a module
	additional_text_edits ?[]TextEdit @[json: 'additionalTextEdits']
	data                  ?CompletionResolveData
}

// Capabilities describes the server's capabilities.
struct Capabilities {
	capabilities Capability
	server_info  ?ServerInfo @[json: 'serverInfo']
}

// ServerInfo identifies the server in the initialize response.
struct ServerInfo {
	name    string
	version ?string
}

// ExecuteCommandOptions lists commands the server supports.
struct ExecuteCommandOptions {
	commands []string
}

// RenameOptions advertises rename support. Setting prepare_provider = true means
// the server also supports textDocument/prepareRename (LSP §3.17 RenameOptions).
struct RenameOptions {
	prepare_provider bool @[json: 'prepareProvider']
}

// FileOperationFilter describes which files match a file operation.
struct FileOperationFilter {
	scheme  ?string
	pattern FileOperationPattern
}

// FileOperationPattern is a glob pattern for file operations.
struct FileOperationPattern {
	glob string
}

// FileOperationRegistrationOptions describes file operations the server wants to receive.
struct FileOperationRegistrationOptions {
	filters []FileOperationFilter
}

// WorkspaceFileOperations advertises server interest in workspace file operations.
struct WorkspaceFileOperations {
	will_create ?FileOperationRegistrationOptions @[json: 'willCreate']
	will_rename ?FileOperationRegistrationOptions @[json: 'willRename']
	will_delete ?FileOperationRegistrationOptions @[json: 'willDelete']
	did_create  ?FileOperationRegistrationOptions @[json: 'didCreate']
	did_rename  ?FileOperationRegistrationOptions @[json: 'didRename']
	did_delete  ?FileOperationRegistrationOptions @[json: 'didDelete']
}

// WorkspaceFoldersServerCapability advertises support for workspace folders
// and runtime folder change notifications.
struct WorkspaceFoldersServerCapability {
	supported            bool
	change_notifications bool @[json: 'changeNotifications']
}

// WorkspaceCapability advertises workspace-level server features.
struct WorkspaceCapability {
	file_operations   ?WorkspaceFileOperations          @[json: 'fileOperations']
	workspace_folders ?WorkspaceFoldersServerCapability @[json: 'workspaceFolders']
}

// CodeLensOptions advertises server support for code lenses.
struct CodeLensOptions {
	resolve_provider ?bool @[json: 'resolveProvider']
}

// DocumentLinkOptions advertises document link support (LSP 3.17
// DocumentLinkOptions). The spec type is an object, not a boolean, so a
// boolean here breaks strict clients. VLS resolves every link target
// up front, so resolve_provider stays unset.
struct DocumentLinkOptions {
	resolve_provider ?bool @[json: 'resolveProvider']
}

// DiagnosticOptions advertises pull diagnostics (LSP 3.17 DiagnosticOptions).
// Document pulls and bounded workspace pulls share the current diagnostic cache.
struct DiagnosticOptions {
	inter_file_dependencies bool @[json: 'interFileDependencies']
	workspace_diagnostics   bool @[json: 'workspaceDiagnostics']
}

// Capability lists supported LSP features for the server.
struct Capability {
	completion_provider                CompletionProvider       @[json: 'completionProvider']
	text_document_sync                 TextDocumentSyncOptions  @[json: 'textDocumentSync']
	signature_help_provider            SignatureHelpOptions     @[json: 'signatureHelpProvider']
	definition_provider                bool                     @[json: 'definitionProvider']
	declaration_provider               bool                     @[json: 'declarationProvider']
	type_definition_provider           bool                     @[json: 'typeDefinitionProvider']
	implementation_provider            bool                     @[json: 'implementationProvider']
	hover_provider                     bool                     @[json: 'hoverProvider']
	references_provider                bool                     @[json: 'referencesProvider']
	rename_provider                    RenameOptions            @[json: 'renameProvider']
	execute_command_provider           ?ExecuteCommandOptions   @[json: 'executeCommandProvider']
	document_formatting_provider       bool                     @[json: 'documentFormattingProvider']
	document_range_formatting_provider bool                     @[json: 'documentRangeFormattingProvider']
	document_link_provider             ?DocumentLinkOptions     @[json: 'documentLinkProvider']
	document_symbol_provider           bool                     @[json: 'documentSymbolProvider']
	workspace_symbol_provider          BoolOrResolveOptions     @[json: 'workspaceSymbolProvider']
	inlay_hint_provider                BoolOrResolveOptions     @[json: 'inlayHintProvider']
	code_action_provider               bool                     @[json: 'codeActionProvider']
	code_lens_provider                 ?CodeLensOptions         @[json: 'codeLensProvider']
	inline_value_provider              bool                     @[json: 'inlineValueProvider']
	linked_editing_range_provider      bool                     @[json: 'linkedEditingRangeProvider']
	on_type_formatting_provider        ?OnTypeFormattingOptions @[json: 'documentOnTypeFormattingProvider']
	semantic_tokens_provider           SemanticTokensOptions    @[json: 'semanticTokensProvider']
	folding_range_provider             bool                     @[json: 'foldingRangeProvider']
	call_hierarchy_provider            bool                     @[json: 'callHierarchyProvider']
	type_hierarchy_provider            bool                     @[json: 'typeHierarchyProvider']
	inline_completion_provider         bool                     @[json: 'inlineCompletionProvider']
	document_highlight_provider        bool                     @[json: 'documentHighlightProvider']
	selection_range_provider           bool                     @[json: 'selectionRangeProvider']
	workspace                          WorkspaceCapability
	position_encoding                  ?string           @[json: 'positionEncoding']
	diagnostic_provider                DiagnosticOptions @[json: 'diagnosticProvider']
}

// OnTypeFormattingOptions describes the triggers for on-type formatting.
struct OnTypeFormattingOptions {
	first_trigger_character string   @[json: 'firstTriggerCharacter']
	more_trigger_characters []string @[json: 'moreTriggerCharacters']
}

// SemanticTokensLegend describes the token types and modifiers used by the server.
struct SemanticTokensLegend {
	token_types     []string @[json: 'tokenTypes']
	token_modifiers []string @[json: 'tokenModifiers']
}

// SemanticTokensOptions advertises semantic token support in server capabilities.
struct SemanticTokensOptions {
	legend SemanticTokensLegend
	full   SemanticTokensFull
	range  bool
}

// SemanticTokens is the response payload for a semantic tokens request.
struct SemanticTokens {
	result_id ?string @[json: 'resultId'] // optional cache key for delta requests
	data      []int
}

// SemanticTokensParams holds parameters for the textDocument/semanticTokens/full request.
struct SemanticTokensParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
}

// FoldingRange represents a collapsible region in a text document.
struct FoldingRange {
	start_line int @[json: 'startLine']
	end_line   int @[json: 'endLine']
	kind       string // 'comment', 'imports', or 'region'
}

// FoldingRangeParams holds parameters for the textDocument/foldingRange request.
struct FoldingRangeParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
}

// CallHierarchyItem represents a function or method node in the call hierarchy.
struct CallHierarchyItem {
	name            string
	kind            int // SymbolKind: 12 = Function, 6 = Method
	uri             string
	range           LSPRange
	selection_range LSPRange @[json: 'selectionRange']
	detail          string
}

// CallHierarchyIncomingCall describes a caller of the queried function.
struct CallHierarchyIncomingCall {
	from        CallHierarchyItem
	from_ranges []LSPRange @[json: 'fromRanges']
}

// CallHierarchyOutgoingCall describes a function called by the queried function.
struct CallHierarchyOutgoingCall {
	to          CallHierarchyItem
	from_ranges []LSPRange @[json: 'fromRanges']
}

// PrepareCallHierarchyParams holds parameters for textDocument/prepareCallHierarchy.
struct PrepareCallHierarchyParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
}

// CallHierarchyIncomingCallsParams holds parameters for callHierarchy/incomingCalls.
struct CallHierarchyIncomingCallsParams {
	item CallHierarchyItem
}

// CallHierarchyOutgoingCallsParams holds parameters for callHierarchy/outgoingCalls.
struct CallHierarchyOutgoingCallsParams {
	item CallHierarchyItem
}

// WorkspaceVlsSettings contains VLS-specific user configuration that affects
// server behaviour. Fields use optional types so that absent keys are ignored
// and existing values are not clobbered.
struct WorkspaceVlsSettings {
	inlay_hints        ?bool @[json: 'inlayHints'] // enable / disable inlay type hints
	diagnostics        ?bool // enable / disable live diagnostics
	coverage_directory ?string @[json: 'coverageDirectory'] // where a coverage run recorded
	ownership          ?bool // opt in to the compiler's ownership checking
}

// WorkspaceInlayHintsSettings supports client payloads that send
// `settings.vls.inlayHints` as a nested object. `enabled` is the master
// switch; `variableTypes` filters the type hints (kind 1, `: int`) and
// `parameterNames` filters the parameter hints (kind 2, `name: `, including
// the field names of positional struct literals, which the compiler reports
// with the same kind). Absent keys keep the current value, so old payloads
// behave exactly as before; unknown keys are ignored by the decoder.
struct WorkspaceInlayHintsSettings {
	enabled         ?bool
	variable_types  ?bool @[json: 'variableTypes']
	parameter_names ?bool @[json: 'parameterNames']
}

// WorkspaceDiagnosticsSettings supports client payloads that send
// `settings.vls.diagnostics.enabled` as a nested object.
struct WorkspaceDiagnosticsSettings {
	enabled ?bool
}

// WorkspaceVlsSettingsCompat mirrors WorkspaceVlsSettings but with nested
// inlay-hints shape used by some clients.
struct WorkspaceVlsSettingsCompat {
	inlay_hints        WorkspaceInlayHintsSettings @[json: 'inlayHints']
	diagnostics        ?bool
	coverage_directory ?string @[json: 'coverageDirectory']
	ownership          ?bool
}

// WorkspaceVlsSettingsNestedDiagnosticsCompat supports flat inlay hints with
// nested diagnostics.
struct WorkspaceVlsSettingsNestedDiagnosticsCompat {
	inlay_hints        ?bool @[json: 'inlayHints']
	diagnostics        WorkspaceDiagnosticsSettings
	coverage_directory ?string @[json: 'coverageDirectory']
	ownership          ?bool
}

// WorkspaceVlsSettingsNestedFeaturesCompat supports both feature settings as
// nested objects.
struct WorkspaceVlsSettingsNestedFeaturesCompat {
	inlay_hints        WorkspaceInlayHintsSettings @[json: 'inlayHints']
	diagnostics        WorkspaceDiagnosticsSettings
	coverage_directory ?string @[json: 'coverageDirectory']
	ownership          ?bool
}

// WorkspaceSettings is the top-level object inside DidChangeConfigurationParams.
struct WorkspaceSettings {
	vls WorkspaceVlsSettings
}

// DidChangeConfigurationParams holds workspace settings sent by the client.
struct DidChangeConfigurationParams {
	settings WorkspaceSettings
}

// WorkspaceSettingsCompat is an alternate decode shape for clients that send
// nested inlay hints under `settings.vls.inlayHints.enabled`.
struct WorkspaceSettingsCompat {
	vls WorkspaceVlsSettingsCompat
}

// DidChangeConfigurationParamsCompat is the alternate top-level settings shape.
struct DidChangeConfigurationParamsCompat {
	settings WorkspaceSettingsCompat
}

struct WorkspaceSettingsNestedDiagnosticsCompat {
	vls WorkspaceVlsSettingsNestedDiagnosticsCompat
}

struct DidChangeConfigurationParamsNestedDiagnosticsCompat {
	settings WorkspaceSettingsNestedDiagnosticsCompat
}

struct WorkspaceSettingsNestedFeaturesCompat {
	vls WorkspaceVlsSettingsNestedFeaturesCompat
}

struct DidChangeConfigurationParamsNestedFeaturesCompat {
	settings WorkspaceSettingsNestedFeaturesCompat
}

// DidChangeConfigurationDirectParams covers clients that send the VLS section
// directly in `settings` (without a nested `settings.vls` object).
struct DidChangeConfigurationDirectParams {
	settings WorkspaceVlsSettings
}

// DidChangeConfigurationDirectParamsCompat covers the direct settings shape
// when `inlayHints` is itself a nested object with `enabled`.
struct DidChangeConfigurationDirectParamsCompat {
	settings WorkspaceVlsSettingsCompat
}

struct DidChangeConfigurationDirectParamsNestedDiagnosticsCompat {
	settings WorkspaceVlsSettingsNestedDiagnosticsCompat
}

struct DidChangeConfigurationDirectParamsNestedFeaturesCompat {
	settings WorkspaceVlsSettingsNestedFeaturesCompat
}

// WorkspaceFolder describes a workspace root provided during initialize.
struct WorkspaceFolder {
	uri  string
	name ?string
}

// WorkspaceFoldersChangeEvent describes workspace folders added/removed at runtime.
struct WorkspaceFoldersChangeEvent {
	added   []WorkspaceFolder
	removed []WorkspaceFolder
}

// DidChangeWorkspaceFoldersParams holds the event for workspace/didChangeWorkspaceFolders.
struct DidChangeWorkspaceFoldersParams {
	event WorkspaceFoldersChangeEvent
}

// GeneralClientCapabilities carries the general section of client capabilities.
struct GeneralClientCapabilities {
	position_encodings ?[]string @[json: 'positionEncodings']
}

// WindowClientCapabilities carries the window section of client capabilities.
struct WindowClientCapabilities {
	work_done_progress bool @[json: 'workDoneProgress']
	show_document      ?ShowDocumentClientCapabilities @[json: 'showDocument']
}

struct ShowDocumentClientCapabilities {
	support bool
}

// DidChangeWatchedFilesClientCapabilities describes support for dynamic watched-files registration.
struct DidChangeWatchedFilesClientCapabilities {
	dynamic_registration bool @[json: 'dynamicRegistration']
}

// CodeLensWorkspaceClientCapabilities describes workspace-level CodeLens support.
struct CodeLensWorkspaceClientCapabilities {
	refresh_support bool @[json: 'refreshSupport']
}

// WorkspaceClientCapabilities carries the workspace section of client capabilities.
struct WorkspaceClientCapabilities {
	configuration            bool
	did_change_watched_files ?DidChangeWatchedFilesClientCapabilities @[json: 'didChangeWatchedFiles']
	code_lens                ?CodeLensWorkspaceClientCapabilities     @[json: 'codeLens']
}

// ClientCapabilities is a minimal subset of the client capabilities object from InitializeParams.
struct ClientCapabilities {
	general       ?GeneralClientCapabilities
	window        ?WindowClientCapabilities
	workspace     ?WorkspaceClientCapabilities
	text_document ?TextDocumentClientCapabilities @[json: 'textDocument']
}

struct TextDocumentClientCapabilities {
	completion ?CompletionClientCapabilities
}

struct CompletionClientCapabilities {
	completion_item ?CompletionItemCapability @[json: 'completionItem']
}

// CompletionList is the preferred completion response shape (LSP §3.17).
// isIncomplete=true tells the client to re-query as the user types.
struct CompletionList {
	is_incomplete bool @[json: 'isIncomplete']
	items         []Detail
}

// ShowMessageParams is the params payload for window/showMessage notifications.
// Type: 1=Error, 2=Warning, 3=Info, 4=Log.
struct ShowMessageParams {
	type_   int @[json: 'type']
	message string
}

struct MessageActionItem {
	title string
}

struct ShowMessageRequestParams {
	type_   int @[json: 'type']
	message string
	actions []MessageActionItem
}

struct ShowDocumentParams {
	uri        string
	take_focus bool @[json: 'takeFocus']
	selection  LSPRange
}

// LogMessageParams is the params payload for window/logMessage notifications.
// Type: 1=Error, 2=Warning, 3=Info, 4=Log.
struct LogMessageParams {
	type_   int @[json: 'type']
	message string
}

// FileSystemWatcher describes a file glob pattern to watch.
struct FileSystemWatcher {
	glob_pattern string @[json: 'globPattern']
}

// WatcherRegisterOptions contains file watcher registration options.
struct WatcherRegisterOptions {
	watchers []FileSystemWatcher
}

// WatcherRegistration registers a single capability with the client.
struct WatcherRegistration {
	id               string
	method           string
	register_options WatcherRegisterOptions @[json: 'registerOptions']
}

// WatcherRegistrationParams is the params for client/registerCapability.
struct WatcherRegistrationParams {
	registrations []WatcherRegistration
}

// RegisterCapabilityRequest is a server-to-client request to register dynamic capabilities.
struct RegisterCapabilityRequest {
	id      int
	method  string = 'client/registerCapability'
	params  WatcherRegistrationParams
	jsonrpc string = '2.0'
}

// WorkDoneProgressBegin is the initial payload for a work-done progress sequence.
struct WorkDoneProgressBegin {
	kind        string = 'begin'
	title       string
	cancellable bool
	message     ?string
	percentage  ?i64
}

// WorkDoneProgressReport sends an incremental update for a work-done progress.
struct WorkDoneProgressReport {
	kind       string = 'report'
	message    ?string
	percentage ?i64
}

// WorkDoneProgressEnd sends the final update for a work-done progress.
struct WorkDoneProgressEnd {
	kind    string = 'end'
	message ?string
}

// ProgressCreateParams is used to request a new progress token from the client.
struct ProgressCreateParams {
	token string
}

// Command represents an LSP command with optional arguments.
struct Command {
	title     string
	command   string
	arguments ?[]json2.Any
}

// CodeLens represents a command that should be shown along with a source text range.
struct CodeLens {
	range   LSPRange
	command ?Command
	data    ?string
}

// CodeLensParams holds parameters for textDocument/codeLens.
struct CodeLensParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
}

// ExecuteCommandParams holds parameters for workspace/executeCommand.
struct ExecuteCommandParams {
	command   string
	arguments ?[]string
}

// InlineValueParams holds parameters for textDocument/inlineValue.
struct InlineValueParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	range         LSPRange
}

// InlineValueText is a simple text-based inline value.
struct InlineValueText {
	range LSPRange
	text  string
}

// LinkedEditingRangeParams holds parameters for textDocument/linkedEditingRange.
struct LinkedEditingRangeParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
}

// LinkedEditingRanges is the result for textDocument/linkedEditingRange.
struct LinkedEditingRanges {
	ranges       []LSPRange
	word_pattern ?string @[json: 'wordPattern']
}

// FileOperationParams is used for willCreateFiles / willRenameFiles / willDeleteFiles.
struct FileOperationParams {
	files []FileOperationItem
}

// FileOperationItem describes a single file involved in a file operation.
struct FileOperationItem {
	uri string
}

// RenameFileItem describes a file rename operation (old → new URI).
struct RenameFileItem {
	old_uri string @[json: 'oldUri']
	new_uri string @[json: 'newUri']
}

// WillRenameFilesParams holds parameters for workspace/willRenameFiles.
struct WillRenameFilesParams {
	files []RenameFileItem
}

// OnTypeFormattingParams holds parameters for textDocument/onTypeFormatting.
struct OnTypeFormattingParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
	ch            string
}

// InitializeParams holds client startup parameters relevant to server workspace scope.
struct InitializeParams {
	root_uri          ?string            @[json: 'rootUri']
	root_path         ?string            @[json: 'rootPath']
	workspace_folders ?[]WorkspaceFolder @[json: 'workspaceFolders']
	capabilities      ?ClientCapabilities
	client_info       ?ClientInfo @[json: 'clientInfo']
}

struct ClientInfo {
	name string
}

// CancelRequestParams holds the id of a request to cancel.
struct CancelRequestParams {
	id int
}

// CompletionItemCapability describes client completion item capabilities.
struct CompletionItemCapability {
	snippet_support bool @[json: 'snippetSupport']
}

// CompletionProvider describes completion trigger characters and options.
struct CompletionProvider {
	trigger_characters []string @[json: 'triggerCharacters']
	resolve_provider   bool     @[json: 'resolveProvider']
}

// SaveOptions configures whether the server wants file text included in
// textDocument/didSave notifications (LSP §3.17 SaveOptions).
struct SaveOptions {
	include_text bool @[json: 'includeText']
}

// TextDocumentSyncOptions describes document synchronization options.
struct TextDocumentSyncOptions {
	open_close           bool @[json: 'openClose']
	change               int         // 1 for Full, 2 for Incremental
	save                 SaveOptions // emit {"includeText":true} to receive text in didSave
	will_save            bool @[json: 'willSave']
	will_save_wait_until bool @[json: 'willSaveWaitUntil']
}

// SignatureHelpOptions describes signature help trigger characters.
struct SignatureHelpOptions {
	trigger_characters []string @[json: 'triggerCharacters']
}

// SignatureHelp contains signature information for a function or method.
struct SignatureHelp {
	signatures       []SignatureInformation
	active_signature int @[json: 'activeSignature']
	active_parameter int @[json: 'activeParameter']
}

// SignatureInformation describes a callable signature.
struct SignatureInformation {
	label      string
	parameters []ParameterInformation
}

// ParameterInformation describes a parameter of a callable signature.
struct ParameterInformation {
	label string
}

// Hover represents hover information at a text document position.
struct Hover {
	contents MarkupContent
	range    ?LSPRange
}

// MarkupContent represents marked up text (markdown or plaintext).
struct MarkupContent {
	kind  string // "plaintext" or "markdown"
	value string
}

// WorkspaceEdit represents changes to many resources managed in the workspace.
struct WorkspaceEdit {
	changes          map[string][]TextEdit
	document_changes ?[]TextDocumentEdit @[json: 'documentChanges']
}

// VersionedTextDocumentIdentifier identifies a versioned text document.
struct VersionedTextDocumentIdentifier {
	uri     string
	version ?i64
}

// OptionalVersionedTextDocumentIdentifier requires an explicit null version
// for closed documents in a WorkspaceEdit. An omitted version is invalid LSP.
struct OptionalVersionedTextDocumentIdentifier {
	uri     string
	version json2.Any
}

// TextDocumentEdit represents a list of edits applied to a versioned document.
struct TextDocumentEdit {
	text_document OptionalVersionedTextDocumentIdentifier @[json: 'textDocument']
	edits         []TextEdit
}

// TextEdit represents a textual edit applicable to a text document.
struct TextEdit {
	range    LSPRange
	new_text string @[json: 'newText']
}

// InlayHintKind 1 = Type hint, 2 = Parameter hint. The compiler reports both:
// variable and const types as 1, call argument and struct field names as 2.
const inlay_hint_kind_type = 1
const inlay_hint_kind_parameter = 2

// InlayHint represents a hint shown inline in the editor (type or parameter).
struct InlayHint {
	position     Position
	label        string
	kind         int  @[json: 'kind']
	padding_left bool @[json: 'paddingLeft']
	tooltip      ?string // e.g. why a struct field is flagged as out of order
	data         ?HintResolveData
}

// CodeAction represents a code action (e.g., quick fix) for the client.
struct CodeAction {
	title        string
	kind         string
	is_preferred ?bool @[json: 'isPreferred'] // true marks the primary fix in the UI
	edit         ?WorkspaceEdit
	// command is what an action carries when the work is done by a tool the
	// server calls, rather than by an edit the server computes. The client runs
	// it through workspace/executeCommand.
	command     ?Command
	diagnostics ?[]LSPDiagnostic
}

// LSP CodeActionParams struct
// CodeActionParams contains parameters for a code action request.
struct CodeActionParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	range         LSPRange
	context       CodeActionContext
}

// CodeActionContext contains context for a code action request.
// `only` restricts the kinds of actions the client wants; `trigger_kind`
// is 1 = Invoked, 2 = Automatic (LSP §3.17 CodeActionContext).
struct CodeActionContext {
	diagnostics  []LSPDiagnostic
	only         ?[]string
	trigger_kind ?i64 @[json: 'triggerKind']
}

// DocumentHighlight represents a highlighted occurrence of a symbol in a document.
// Kind: 1 = Text, 2 = Read, 3 = Write.
struct DocumentHighlight {
	range LSPRange
	kind  int
}

// DocumentHighlightParams holds parameters for textDocument/documentHighlight.
struct DocumentHighlightParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
}

// SelectionRange represents a range for smart selection expansion.
// A parent SelectionRange (pointer) holds the next larger enclosing range.
struct SelectionRange {
	range  LSPRange
	parent ?&SelectionRange
}

// to_json is a custom json2 encoder for SelectionRange. json2's compile-time
// encoder cannot derive an encoder for the self-referential `?&SelectionRange`
// parent field, so we serialize the recursive parent chain by hand. Implementing
// the JsonEncoder interface makes json2 call this instead of generating code.
pub fn (s SelectionRange) to_json() string {
	mut out := '{"range":${lsprange_to_json(s.range)}'
	if p := s.parent {
		out += ',"parent":${p.to_json()}'
	}
	out += '}'
	return out
}

// position_to_json and lsprange_to_json encode Position/LSPRange without pulling
// a json dependency into the (otherwise pure) type-definition file.
fn position_to_json(p Position) string {
	return '{"line":${p.line},"character":${p.char}}'
}

fn lsprange_to_json(r LSPRange) string {
	return '{"start":${position_to_json(r.start)},"end":${position_to_json(r.end)}}'
}

// SelectionRangeParams holds parameters for textDocument/selectionRange.
struct SelectionRangeParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	positions     []Position
}

// SemanticTokensRangeParams holds parameters for textDocument/semanticTokens/range.
struct SemanticTokensRangeParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	range         LSPRange
}

// DocumentRangeFormattingParams holds parameters for textDocument/rangeFormatting.
struct DocumentRangeFormattingParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	range         LSPRange
	options       FormattingOptions
}

// DocumentLink is one clickable link in a document: the range of the text that
// carries it and the URI it opens.
struct DocumentLink {
	range  LSPRange
	target string
}

// DocumentLinkParams holds parameters for textDocument/documentLink.
struct DocumentLinkParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
}

// DidChangeWatchedFilesParams holds file-change events sent by the client watcher.
struct DidChangeWatchedFilesParams {
	changes []FileEvent
}

// FileEvent describes a single file-watcher event.
// Type: 1 = Created, 2 = Changed, 3 = Deleted.
struct FileEvent {
	uri        string
	event_type int @[json: 'type']
}

enum Method {
	unknown
	initialize
	initialized
	did_open
	did_change
	did_close
	did_save
	definition
	declaration
	type_definition
	implementation
	completion
	completion_resolve
	signature_help
	hover
	references
	rename
	prepare_rename
	formatting
	document_symbols
	workspace_symbol
	workspace_symbol_resolve
	inlay_hint
	inlay_hint_resolve
	code_action
	semantic_tokens
	semantic_tokens_delta
	folding_range
	callhierarchy_prepare
	callhierarchy_incoming
	callhierarchy_outgoing
	typehierarchy_prepare
	typehierarchy_supertypes
	typehierarchy_subtypes
	workspace_did_change_configuration
	workspace_did_change_workspace_folders
	document_highlight
	selection_range
	semantic_tokens_range
	range_formatting
	document_link
	will_save
	will_save_wait_until
	did_change_watched_files
	code_lens
	code_lens_resolve
	execute_command
	inline_value
	inline_completion
	linked_editing_range
	will_create_files
	will_rename_files
	will_delete_files
	did_create_files
	did_rename_files
	did_delete_files
	on_type_formatting
	diagnostic
	workspace_diagnostic
	set_trace
	cancel_request
	shutdown
	exit
}

// TextDocumentPositionParams for position-based requests
struct TextDocumentPositionParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
}

// DidOpenTextDocumentItem contains the document payload sent by didOpen.
// LSP includes the full in-memory file text in this object.
struct DidOpenTextDocumentItem {
	uri         string
	language_id ?string @[json: 'languageId']
	version     ?i64
	text        ?string
}

// DidOpenTextDocumentParams for didOpen.
struct DidOpenTextDocumentParams {
	text_document DidOpenTextDocumentItem @[json: 'textDocument']
}

// DidChangeTextDocumentParams for didChange
struct DidChangeTextDocumentParams {
	text_document   VersionedTextDocumentIdentifier @[json: 'textDocument']
	content_changes []ContentChange                 @[json: 'contentChanges']
}

// DidCloseTextDocumentParams for didClose
struct DidCloseTextDocumentParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
}

// DidSaveTextDocumentParams for didSave
struct DidSaveTextDocumentParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	text          ?string
}

// WillSaveTextDocumentParams for willSave/willSaveWaitUntil.
// Reason: 1 = Manual, 2 = AfterDelay, 3 = FocusOut.
struct WillSaveTextDocumentParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	reason        int
}

// ReferenceContext carries the includeDeclaration flag for references requests.
struct ReferenceContext {
	include_declaration bool @[json: 'includeDeclaration']
}

// ReferenceParams for references
struct ReferenceParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
	context       ReferenceContext
}

// RenameParams for rename
struct RenameParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	position      Position
	new_name      string @[json: 'newName']
}

// FormattingOptions carries client formatting preferences (LSP §3.17).
// VLS ignores these and always delegates to `v fmt`.
struct FormattingOptions {
	tab_size      int  @[json: 'tabSize']
	insert_spaces bool @[json: 'insertSpaces']
}

// DocumentFormattingParams for formatting
struct DocumentFormattingParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	options       FormattingOptions
}

// DocumentSymbolParams for documentSymbol
struct DocumentSymbolParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
}

// InlayHintParams for inlayHint
struct InlayHintParams {
	text_document TextDocumentIdentifier @[json: 'textDocument']
	range         LSPRange
}

// WorkspaceSymbolParams for workspace/symbol
struct WorkspaceSymbolParams {
	query string
}

fn Method.from_string(s string) Method {
	if s.len > 0 && s[0] == 36 {
		return match s[1..] {
			'/setTrace' { .set_trace }
			'/cancelRequest' { .cancel_request }
			else { .unknown }
		}
	}
	return match s {
		'initialize' { .initialize }
		'initialized' { .initialized }
		'textDocument/didOpen' { .did_open }
		'textDocument/didChange' { .did_change }
		'textDocument/didClose' { .did_close }
		'textDocument/didSave' { .did_save }
		'textDocument/definition' { .definition }
		'textDocument/declaration' { .declaration }
		'textDocument/typeDefinition' { .type_definition }
		'textDocument/implementation' { .implementation }
		'textDocument/completion' { .completion }
		'completionItem/resolve' { .completion_resolve }
		'textDocument/signatureHelp' { .signature_help }
		'textDocument/hover' { .hover }
		'textDocument/references' { .references }
		'textDocument/rename' { .rename }
		'textDocument/prepareRename' { .prepare_rename }
		'textDocument/formatting' { .formatting }
		'textDocument/documentSymbol' { .document_symbols }
		'workspace/symbol' { .workspace_symbol }
		'workspaceSymbol/resolve' { .workspace_symbol_resolve }
		'textDocument/inlayHint' { .inlay_hint }
		'inlayHint/resolve' { .inlay_hint_resolve }
		'textDocument/codeAction' { .code_action }
		'textDocument/semanticTokens/full' { .semantic_tokens }
		'textDocument/semanticTokens/full/delta' { .semantic_tokens_delta }
		'textDocument/foldingRange' { .folding_range }
		'textDocument/prepareCallHierarchy' { .callhierarchy_prepare }
		'callHierarchy/incomingCalls' { .callhierarchy_incoming }
		'callHierarchy/outgoingCalls' { .callhierarchy_outgoing }
		'textDocument/prepareTypeHierarchy' { .typehierarchy_prepare }
		'typeHierarchy/supertypes' { .typehierarchy_supertypes }
		'typeHierarchy/subtypes' { .typehierarchy_subtypes }
		'workspace/didChangeConfiguration' { .workspace_did_change_configuration }
		'workspace/didChangeWorkspaceFolders' { .workspace_did_change_workspace_folders }
		'textDocument/documentHighlight' { .document_highlight }
		'textDocument/selectionRange' { .selection_range }
		'textDocument/semanticTokens/range' { .semantic_tokens_range }
		'textDocument/rangeFormatting' { .range_formatting }
		'textDocument/documentLink' { .document_link }
		'textDocument/willSave' { .will_save }
		'textDocument/willSaveWaitUntil' { .will_save_wait_until }
		'workspace/didChangeWatchedFiles' { .did_change_watched_files }
		'textDocument/codeLens' { .code_lens }
		'codeLens/resolve' { .code_lens_resolve }
		'workspace/executeCommand' { .execute_command }
		'textDocument/inlineValue' { .inline_value }
		'textDocument/inlineCompletion' { .inline_completion }
		'textDocument/linkedEditingRange' { .linked_editing_range }
		'workspace/willCreateFiles' { .will_create_files }
		'workspace/willRenameFiles' { .will_rename_files }
		'workspace/willDeleteFiles' { .will_delete_files }
		'workspace/didCreateFiles' { .did_create_files }
		'workspace/didRenameFiles' { .did_rename_files }
		'workspace/didDeleteFiles' { .did_delete_files }
		'textDocument/onTypeFormatting' { .on_type_formatting }
		'textDocument/diagnostic' { .diagnostic }
		'workspace/diagnostic' { .workspace_diagnostic }
		'shutdown' { .shutdown }
		'exit' { .exit }
		else { .unknown }
	}
}

fn (m Method) str() string {
	return match m {
		.unknown { 'unknown' }
		.initialize { 'initialize' }
		.initialized { 'initialized' }
		.did_open { 'textDocument/didOpen' }
		.did_change { 'textDocument/didChange' }
		.did_close { 'textDocument/didClose' }
		.did_save { 'textDocument/didSave' }
		.definition { 'textDocument/definition' }
		.declaration { 'textDocument/declaration' }
		.type_definition { 'textDocument/typeDefinition' }
		.implementation { 'textDocument/implementation' }
		.completion { 'textDocument/completion' }
		.completion_resolve { 'completionItem/resolve' }
		.signature_help { 'textDocument/signatureHelp' }
		.hover { 'textDocument/hover' }
		.references { 'textDocument/references' }
		.rename { 'textDocument/rename' }
		.prepare_rename { 'textDocument/prepareRename' }
		.formatting { 'textDocument/formatting' }
		.document_symbols { 'textDocument/documentSymbol' }
		.workspace_symbol { 'workspace/symbol' }
		.workspace_symbol_resolve { 'workspaceSymbol/resolve' }
		.inlay_hint { 'textDocument/inlayHint' }
		.inlay_hint_resolve { 'inlayHint/resolve' }
		.code_action { 'textDocument/codeAction' }
		.semantic_tokens { 'textDocument/semanticTokens/full' }
		.semantic_tokens_delta { 'textDocument/semanticTokens/full/delta' }
		.folding_range { 'textDocument/foldingRange' }
		.callhierarchy_prepare { 'textDocument/prepareCallHierarchy' }
		.callhierarchy_incoming { 'callHierarchy/incomingCalls' }
		.callhierarchy_outgoing { 'callHierarchy/outgoingCalls' }
		.typehierarchy_prepare { 'textDocument/prepareTypeHierarchy' }
		.typehierarchy_supertypes { 'typeHierarchy/supertypes' }
		.typehierarchy_subtypes { 'typeHierarchy/subtypes' }
		.workspace_did_change_configuration { 'workspace/didChangeConfiguration' }
		.workspace_did_change_workspace_folders { 'workspace/didChangeWorkspaceFolders' }
		.document_highlight { 'textDocument/documentHighlight' }
		.selection_range { 'textDocument/selectionRange' }
		.semantic_tokens_range { 'textDocument/semanticTokens/range' }
		.range_formatting { 'textDocument/rangeFormatting' }
		.document_link { 'textDocument/documentLink' }
		.will_save { 'textDocument/willSave' }
		.will_save_wait_until { 'textDocument/willSaveWaitUntil' }
		.did_change_watched_files { 'workspace/didChangeWatchedFiles' }
		.code_lens { 'textDocument/codeLens' }
		.code_lens_resolve { 'codeLens/resolve' }
		.execute_command { 'workspace/executeCommand' }
		.inline_value { 'textDocument/inlineValue' }
		.inline_completion { 'textDocument/inlineCompletion' }
		.linked_editing_range { 'textDocument/linkedEditingRange' }
		.will_create_files { 'workspace/willCreateFiles' }
		.will_rename_files { 'workspace/willRenameFiles' }
		.will_delete_files { 'workspace/willDeleteFiles' }
		.did_create_files { 'workspace/didCreateFiles' }
		.did_rename_files { 'workspace/didRenameFiles' }
		.did_delete_files { 'workspace/didDeleteFiles' }
		.on_type_formatting { 'textDocument/onTypeFormatting' }
		.diagnostic { 'textDocument/diagnostic' }
		.workspace_diagnostic { 'workspace/diagnostic' }
		.set_trace { u8(36).ascii_str() + '/setTrace' }
		.cancel_request { u8(36).ascii_str() + '/cancelRequest' }
		.shutdown { 'shutdown' }
		.exit { 'exit' }
	}
}
