# Managing YSWS: active on the sent-print form or not, which HCB organization
# pays for their prints, and the organizers to ping.
module Admin
  class YswsController < BaseController
    def index
      @show = %w[active inactive].include?(params[:show]) ? params[:show] : "all"
      @all_rows = YswsDirectory.all
      @rows = case @show
              when "active" then @all_rows.select(&:active)
              when "inactive" then @all_rows.reject(&:active)
              else @all_rows
              end
      @missing = YswsDirectory.every_name.reject { |n| @all_rows.any? { _1.name.casecmp?(n) } }
      counts = PrintReview.list(status: "all").group_by { _1.ysws.to_s.downcase }
      @counts = counts.transform_values { |ps| { total: ps.size, pending: ps.count(&:reviewable?) } }
      @people = SlackDirectory.people(@rows.flat_map(&:organizers))
    end

    def create
      org = verified_org(params[:hcb_org])
      row = YswsDirectory.create!(name: params[:name], active: params[:active] == "1", hcb_org: org,
                                  organizers: params[:organizers], notes: params[:notes])
      Event.admin("ysws_created", actor: admin_email, result: "ok", summary: "#{row.name}#{" (active)" if row.active}#{" · #{row.hcb_org}" if row.hcb_org}")
      redirect_to admin_ysws_index_path(anchor: "ysws-#{row.id}"), notice: "Added #{row.name}."
    rescue YswsDirectory::Invalid => e
      redirect_to admin_ysws_index_path(anchor: "new"), alert: e.message
    end

    def update
      attrs = params.permit(:active, :hcb_org, :organizers, :notes).to_h.symbolize_keys
      attrs[:active] = attrs[:active] == "1" if attrs.key?(:active)
      attrs[:hcb_org] = verified_org(attrs[:hcb_org]) if attrs.key?(:hcb_org)
      changed = YswsDirectory.update!(params[:id], **attrs)
      row = YswsDirectory.find!(params[:id])
      if changed.any?
        Event.admin("ysws_updated", actor: admin_email, result: "ok", summary: "#{row.name}: #{changed.to_sentence} (#{row.active ? "active" : "inactive"}#{", #{row.hcb_org}" if row.hcb_org})")
      end
      redirect_to admin_ysws_index_path(anchor: "ysws-#{row.id}"), notice: changed.any? ? "Saved #{row.name}'s #{changed.to_sentence}." : "Nothing to change."
    rescue YswsDirectory::Invalid => e
      redirect_to admin_ysws_index_path(anchor: "ysws-#{params[:id]}"), alert: e.message
    end

    # Turns Slack pings on or off for one organizer.
    def ping
      muted = params[:muted] == "1"
      row = YswsDirectory.set_muted!(params[:id], params[:slack_id], muted)
      name = SlackDirectory.people([params[:slack_id]])[params[:slack_id]]&.name || params[:slack_id]
      who = name == params[:slack_id] ? name : "#{name} (#{params[:slack_id]})"
      Event.admin("ysws_updated", actor: admin_email, result: "ok", summary: "#{row.name}: #{muted ? "stopped pinging" : "pinging"} #{who}")
      redirect_to admin_ysws_index_path(show: params[:show].presence, anchor: "ysws-#{row.id}"),
                  notice: muted ? "#{name} won't be pinged about #{row.name} any more." : "#{name} will be pinged about #{row.name} again."
    rescue YswsDirectory::Invalid => e
      redirect_to admin_ysws_index_path(anchor: "ysws-#{params[:id]}"), alert: e.message
    end

    private

    # The slug, checked against HCB when it's connected (a typo would make
    # approvals fail later).
    def verified_org(raw)
      org = YswsDirectory.clean_org(raw)
      return org if org.empty?
      HcbClient.instance.organization(org)
      org
    rescue HcbClient::NotConnected
      org # can't check; approvals will say if it's wrong
    rescue HcbClient::Error => e
      raise YswsDirectory::Invalid, e.status == 404 ? "HCB has no organization called \"#{org}\" (or the connected account can't see it)." : "Couldn't check \"#{org}\" on HCB (#{e.message}). Try again."
    end
  end
end
