# Renders error pages for config.exceptions_app. Only 404 gets the designed
# page (it's by far the most common, and links to it get shared); anything
# else, or a 404 page that fails to render, falls back to public/*.html.
class ErrorsController < ApplicationController
  PUBLIC = ActionDispatch::PublicExceptions.new(Rails.public_path)

  def self.dispatch(env)
    status = env["PATH_INFO"].to_s.delete_prefix("/").to_i
    return PUBLIC.call(env) unless status == 404
    action(:not_found).call(env)
  rescue StandardError => e
    Rails.logger.error("404 page failed: #{e.class}: #{e.message}")
    PUBLIC.call(env)
  end

  def not_found
    # Missing files (images, icons, scripts) just get a bare 404.
    return head :not_found if request.original_fullpath.split("?").first.to_s.match?(/\.(?!html?\z)[A-Za-z0-9]{1,8}\z/)
    respond_to do |format|
      format.html { render status: :not_found }
      format.json { render json: { ok: false, message: "That page doesn't exist (any more). Reload and try again." }, status: :not_found }
      format.any { head :not_found }
    end
  end
end
