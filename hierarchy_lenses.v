module main

import json2

// Inheritor lenses distinguish subinterfaces from concrete implementations.
// Superinterface lenses show structural contracts satisfied by a type.
fn (mut app App) interface_hierarchy_locations(uri string, position Position, supertypes bool) []Location {
	typ := app.navigation_type_at(uri, position) or { return []Location{} }
	item := navigation_item(typ, app.position_encoding)
	response := app.navigation_hierarchy(Request{ params: json2.encode(TypeHierarchyParams{ item: item }) }, supertypes)
	if response.result is []CallHierarchyItem {
		items := response.result as []CallHierarchyItem
		return items.filter(it.kind == sym_kind_interface).map(Location{ uri: it.uri, range: it.selection_range })
	}
	return []Location{}
}
