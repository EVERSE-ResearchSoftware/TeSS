module Searchable
  # Associations that are used on the index pages. Eager load them to prevent N+1 queries.
  EAGER_LOADABLE = [:content_provider, :ontology_term_links, :edit_suggestion, :materials, :events,
                    :training_coordinators].freeze

  extend ActiveSupport::Concern

  class_methods do
    def facet_keys
      @facet_keys ||= (facet_fields | Facets.special) # Memoize things like this so we don't have to recompute in each request.
    end

    # Allows multiple of the same param, i.e. operations=bla foo operations[]=foo&operations[]=bar
    def facet_keys_with_multiple
      @facet_keys_with_multiple ||= (facet_keys | facet_keys.map { |key| { key => [] } })
    end

    def search_and_facet_keys
      @search_and_facet_keys ||= ([:q] | facet_keys_with_multiple)
    end

    def user_can_curate_unapproved_in_space?(user, space)
      return false unless user
      return true if user.is_admin?
      return true if space && !space.default? && user.has_space_role?(space, 'admin')
      return true if user.is_curator? && (space.nil? || space.default? || !space.is_private)

      false
    end

    # Restricts Solr matches before computing totals, facets or pagination.
    #
    # search:: The Sunspot query DSL.
    # user:: The current user, or nil.
    # include_disabled:: Whether the search explicitly includes disabled records.
    # Returns:: The last query restriction applied, or nil.
    def filter_resource_visibility(search, user, include_disabled: false)
      return unless name == 'Material' || name == 'Event'

      search.with(:visible, true) unless include_disabled
      return if user&.is_admin?

      accessible_space_ids = ApplicationPolicy::Scope.accessible_space_ids(user)
      inaccessible_space_ids = Space.where.not(id: accessible_space_ids).pluck(:id)
      search.without(:space_id, inaccessible_space_ids) if inaccessible_space_ids.any?
      return unless TeSS::Config.feature["#{model_name.singular}_under_admin_approval"]

      admin_space_ids = user ? user.space_roles.where(key: 'admin').pluck(:space_id) : []
      public_space_ids = Space.where(is_private: [false, nil]).pluck(:id) if user&.is_curator?
      approval_label = I18n.t("#{model_name.plural}.approval_status.approved")
      search.any_of do
        with(:approval_status, approval_label)
        with(:user_id, user.id) if user
        with(:space_id, admin_space_ids) if admin_space_ids.any?
        if public_space_ids
          with(:space_id, nil)
          with(:space_id, public_space_ids) if public_space_ids.any?
        end
      end
    end

    # Searches and filters resources of the including model using Solr (via Sunspot),
    # applying space-based visibility, facets, sorting and pagination in a single query.
    #
    # Space filtering is applied before any other constraint: if +space+ is a specific
    # (non-default) space, only resources belonging to that space are returned; on the
    # default space, resources belonging to private spaces that are inaccessible to
    # +user+ are excluded via a Solr +without+ clause, leaving default-space resources
    # (those with no +space_id+) visible by default.
    #
    # user::             The currently authenticated user, or +nil+ for anonymous requests.
    #                    Used to determine which private spaces are accessible and to scope
    #                    ownership/collaboration facets.
    # search_params::    Full-text search string forwarded to Solr. Defaults to an empty string.
    # selected_facets::  Hash of active facet filters (field name → value). Special facets
    #                    (see +Facets.special+) are handled separately from normal ones.
    # page::             Current page number for pagination. Defaults to +1+.
    # sort_by::          Sort key string (+nil+ or <tt>'default'</tt> uses the model-specific
    #                    default ordering; other accepted values: <tt>'early'</tt>,
    #                    <tt>'late'</tt>, <tt>'rel'</tt>, <tt>'mod'</tt>, <tt>'new'</tt>,
    #                    <tt>'finished'</tt>, or any field name accepted by Solr).
    # per_page::         Number of results per page. Defaults to +30+.
    # space::            The +Space+ to scope results to, or +nil+ / the default space to
    #                    search across all spaces the user can access.
    #
    # Returns:: A +Sunspot::Search::StandardSearch+ result object whose +#results+ contain
    #           the matching, access-filtered, paginated model instances.
    def search_and_filter(user, search_params = '', selected_facets = {}, page: 1, sort_by: nil, per_page: 30, space: nil)
      includes = Searchable::EAGER_LOADABLE.select { |a| reflections.key?(a.to_s) }

      has_space = attribute_method?(:space_id)
      has_public = attribute_method?(:public)
      has_collaborators = attribute_method?(:collaborators)

      accessible_space_ids = nil
      inaccessible_space_ids = nil

      if has_space && (space.nil? || space.default?) && !user&.is_admin? && name != 'Material' && name != 'Event'
        inaccessible_spaces = Space.where(is_private: true)
        if user
          accessible_admin_spaces = user.space_roles.where(key: 'admin').select(:space_id)
          inaccessible_spaces = inaccessible_spaces.where.not(id: accessible_admin_spaces)
        end
        inaccessible_space_ids = inaccessible_spaces.pluck(:id)
      end

      model = self
      include_disabled = (selected_facets['include_disabled'] || selected_facets[:include_disabled]).to_s == 'true'

      search(include: includes) do
        model.filter_resource_visibility(self, user, include_disabled: include_disabled)
        if has_space
          if space && !space.default?
            with(:space_id, space.id)
          else
            if inaccessible_space_ids.present?
              without(:space_id, inaccessible_space_ids)
            end
          end
        end

        fulltext search_params
        active_facets = {}
        normal_facets = selected_facets.except(*Facets.special)

        any do
          normal_facets.each do |facet_title, facet_value|
            any do
              active_facets[facet_title] ||= []
              val = Facets.process(facet_title, facet_value)
              active_facets[facet_title] << with(facet_title, val)
            end
          end
        end

        if sort_by && sort_by != 'default'
          case sort_by
          when 'early'
              # Sort by start date asc
              order_by(:start, :asc)
            when 'late'
              # Sort by start date desc
              order_by(:start, :desc)
            when 'rel'
              # Sort by relevance
            when 'mod'
              # Sort by last modified
              order_by(:updated_at, :desc)
            when 'new'
              # Sort by newest
              order_by(:created_at, :desc)
            when 'finished'
              # Sort by last finished
              order_by(:finished_at, :desc)
            else
              order_by(:sort_title, sort_by.to_sym)
          end
        else
          case name
            when 'Event'
              order_by(:start, :asc)
            when 'ContentProvider'
              order_by(:count, :desc)
            when 'Material'
              order_by(:approval_status, :asc)
            else
              order_by(:sort_title, :asc)
          end
        end

        paginate page: page, per_page: per_page unless page.nil?;

        Facets.special.each do |facet_title|
          if Facets.applicable?(facet_title, self)
            facet_value = Facets.process(facet_title, selected_facets[facet_title])
            Facets.send(facet_title.to_sym, self, facet_value, user)
          end
        end

        if name == 'Trainer' || name == 'Profile'
          any_of { with(:public, true) }
        elsif has_public && !(user&.is_admin? || user&.is_curator?)
          any_of do
            with(:public, true)
            with(:user_id, user.id) if user
            with(:collaborator_ids, user.id) if user && has_collaborators
          end
        end

        if name == 'Source' && !user_can_curate_unapproved_in_space?(user, space)
          any_of do
            with(:approval_status, I18n.t('sources.approval_status.approved'))
            with(:user_id, user.id) if user.present?
          end
        end

        if name == 'Source' && !user_can_curate_unapproved_in_space?(user, space)
          any_of do
            with(:approval_status, I18n.t('sources.approval_status.approved'))
            with(:user_id, user.id) if user.present?
          end
        end

        facet_fields.each do |ff|
          facet ff, exclude: active_facets[ff]
        end
      end
    end
  end

  def failing?
    if respond_to?(:link_monitor)
      return false if link_monitor.nil?
      return link_monitor.failing?
    end
    false
  end
end
