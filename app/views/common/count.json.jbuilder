relevant_params = search_and_facet_params.reject { |k, v| v.blank? }

json.count(@search_results ? @search_results.total : @index_resources.total_entries)
json.url polymorphic_url(@model, relevant_params)
json.params relevant_params
