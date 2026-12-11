module StatusHelper
  # Human-readable wording for SystemStatus.delivery_eta, shown in the
  # "Loops delivery" section of /internal-dashboard.
  def delivery_eta_text(eta)
    return "&ndash;".html_safe unless eta.is_a?(Hash)

    window = eta_window_text(eta["window_seconds"])
    case eta["state"]
    when "caught_up"
      "Caught up (nothing waiting)"
    when "stalled"
      "Unknown: nothing finished in the last #{window}"
    when "estimating"
      text = "#{eta_duration_text(eta['eta_seconds'])} " \
             "(at #{eta_rate_text(eta['rate_per_minute'])}, the pace of the last #{window})"
      text += ". New changes are arriving faster than that, so it will take longer." if eta["backlog_growing"]
      text
    else
      "&ndash;".html_safe
    end
  end

  # Approximate, rounded up so the estimate never undersells the wait:
  # "under a minute", "~7 min", "~2 h 5 min", "~3 days 4 h".
  def eta_duration_text(seconds)
    seconds = seconds.to_i
    return "under a minute" if seconds < 60

    minutes = (seconds / 60.0).ceil
    return "~#{minutes} min" if minutes < 60

    if minutes < 24 * 60
      hours, mins = minutes.divmod(60)
      return mins.zero? ? "~#{hours} h" : "~#{hours} h #{mins} min"
    end

    hours = (minutes / 60.0).ceil
    days, hrs = hours.divmod(24)
    day_word = days == 1 ? "day" : "days"
    days = number_with_delimiter(days)
    hrs.zero? ? "~#{days} #{day_word}" : "~#{days} #{day_word} #{hrs} h"
  end

  private

  def eta_rate_text(rate_per_minute)
    rate = rate_per_minute.to_f
    shown = rate >= 10 ? number_with_delimiter(rate.round) : rate.round(1).to_s
    "#{shown}/min"
  end

  def eta_window_text(window_seconds)
    minutes = (window_seconds.to_i / 60.0).round
    minutes == 60 ? "hour" : "#{minutes} min"
  end
end
