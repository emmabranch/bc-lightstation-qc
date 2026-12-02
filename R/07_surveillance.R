# 07_surveillance.R
# Two checks borrowed from epidemiology, for the "An epidemiologist's view" page.
#
# 1. Outbreak detection for the ocean
#    Public health surveillance uses CUSUM charts to spot when case counts
#    start rising above what's expected. Here the same idea is applied to
#    weekly sea temperature anomalies, and its alarm dates are compared with
#    the standard marine heatwave definition (Hobday et al. 2016: at least
#    5 consecutive days above the 90th percentile for that day of year).
#
# 2. Informative missingness
#    Months with fewer than 15 valid days are left out of the heatwave maps.
#    If those months were more often warm (or cool), the maps would be biased.
#    This checks whether excluded months, and QC flags, cluster in warm periods.
#
# Input:  data/output/bc_lightstation_sst_qc.csv
# Output: data/processed/surveillance_stations.csv
#         data/processed/surveillance_weekly.csv
#         data/processed/missingness.rds
#         figures/surveillance_example.png

library(dplyr)
library(tidyr)
library(ggplot2)
source("R/config.R")
source("R/theme_eb.R")
eb_use("bc-lightstation-qc")

qc <- readr::read_csv("data/output/bc_lightstation_sst_qc.csv", show_col_types = FALSE)

# ---- Daily climatology: mean and 90th percentile for each day of year ----
# Following Hobday et al. (2016): an 11-day window around each day of year in
# the 1991 to 2020 baseline, then smoothed with a 31-day moving average.

day_of_year <- function(date) {
  y    <- as.integer(format(date, "%Y"))
  doy  <- as.integer(format(date, "%j"))
  leap <- (y %% 4 == 0 & y %% 100 != 0) | y %% 400 == 0
  pmin(ifelse(leap & doy > 59, doy - 1, doy), 365)   # drop 29 February
}

smooth_circular <- function(a, width = 31) {
  half <- width %/% 2
  x <- c(tail(a, half), a, head(a, half))
  as.numeric(stats::filter(x, rep(1 / width, width), sides = 2))[(half + 1):(half + 365)]
}

climatology <- function(df) {
  base <- df |> filter(between(as.integer(format(date, "%Y")), CLIM_START, CLIM_END))
  stats_by_day <- sapply(1:365, function(k) {
    window <- ((k + (-5:5) - 1) %% 365) + 1
    v <- base$sst[base$doy %in% window]
    c(mean(v), quantile(v, 0.9, names = FALSE))
  })
  tibble(doy = 1:365,
         clim = smooth_circular(stats_by_day[1, ]),
         p90  = smooth_circular(stats_by_day[2, ]))
}

valid <- qc |>
  filter(qc_aggregate %in% c(1, 2), !is.na(sst)) |>
  select(station, date, sst) |>
  mutate(doy = day_of_year(date))

# One row per station-day, including days with no valid value, so that runs
# of warm days are broken by gaps rather than joined across them
daily <- valid |>
  group_by(station) |>
  group_modify(function(df, key) {
    cl <- climatology(df)
    tibble(date = seq(min(df$date), max(df$date), by = "day")) |>
      left_join(select(df, date, sst), by = "date") |>
      mutate(doy = day_of_year(date)) |>
      left_join(cl, by = "doy") |>
      mutate(anomaly = sst - clim,
             above   = !is.na(sst) & sst > p90)
  }) |>
  mutate(run_id = cumsum(above != lag(above, default = first(above)))) |>
  group_by(station, run_id) |>
  mutate(mhw = above & n() >= 5) |>
  ungroup()

# ---- 1. CUSUM on weekly anomalies ----
# Weekly means (weeks with at least 4 valid days), standardised against
# 1991 to 2012, so the baseline ends before the heatwave. One-sided CUSUM with
# reference value k = 0.5 and decision threshold h = 4; the sum resets to zero
# after each alarm, as in routine disease surveillance.
cusum_k <- 0.5
cusum_h <- 4

cusum_alarms <- function(z, k = cusum_k, h = cusum_h) {
  s <- 0
  alarm <- logical(length(z))
  for (i in seq_along(z)) {
    s <- max(0, s + z[i] - k)
    if (s > h) { alarm[i] <- TRUE; s <- 0 }
  }
  alarm
}

weekly <- daily |>
  mutate(week = as.Date(cut(date, "week"))) |>
  group_by(station, week) |>
  summarise(anomaly = mean(anomaly, na.rm = TRUE),
            n_valid = sum(!is.na(sst)),
            mhw     = any(mhw),
            .groups = "drop") |>
  filter(n_valid >= 4) |>
  group_by(station) |>
  mutate(base_mean = mean(anomaly[week < as.Date("2013-01-01")]),
         base_sd   = sd(anomaly[week < as.Date("2013-01-01")]),
         z         = (anomaly - base_mean) / base_sd,
         alarm     = cusum_alarms(z)) |>
  ungroup()

heatwave_start <- as.Date("2014-06-01")
heatwave_end   <- as.Date("2016-12-31")

stations <- weekly |>
  group_by(station) |>
  summarise(
    first_alarm      = min(week[alarm & between(week, heatwave_start, heatwave_end)]),
    alarms_per_year_before = sum(alarm & week < as.Date("2013-01-01")) /
                             (sum(week < as.Date("2013-01-01")) / 52.18),
    alarms_per_year_during = sum(alarm & between(week, heatwave_start, heatwave_end)) /
                             (sum(between(week, heatwave_start, heatwave_end)) / 52.18),
    .groups = "drop"
  ) |>
  left_join(
    daily |>
      filter(mhw, between(date, heatwave_start, heatwave_end)) |>
      group_by(station) |>
      summarise(first_mhw_day = min(date), .groups = "drop"),
    by = "station"
  ) |>
  mutate(days_alarm_before_mhw = as.integer(first_mhw_day - first_alarm))

readr::write_csv(stations, "data/processed/surveillance_stations.csv")
readr::write_csv(select(weekly, station, week, anomaly, z, mhw, alarm),
                 "data/processed/surveillance_weekly.csv")

# ---- 2. Informative missingness ----
monthly <- qc |>
  mutate(year  = as.integer(format(date, "%Y")),
         month = as.integer(format(date, "%m")),
         valid = qc_aggregate %in% c(1, 2) & !is.na(sst),
         flag  = qc_aggregate %in% c(3, 4)) |>
  filter(between(year, CLIM_START, 2025)) |>
  group_by(station, year, month) |>
  summarise(n_any = sum(!is.na(sst)), n_valid = sum(valid),
            sst = mean(sst, na.rm = TRUE), .groups = "drop") |>
  mutate(excluded = n_valid < 15,
         month_date = as.Date(sprintf("%d-%02d-01", year, month)))

month_clim <- monthly |>
  filter(!excluded, between(year, CLIM_START, CLIM_END)) |>
  group_by(station, month) |>
  summarise(clim = mean(sst), .groups = "drop")

monthly <- monthly |>
  left_join(month_clim, by = c("station", "month")) |>
  mutate(anomaly = sst - clim,   # uses every value recorded that month, flagged or not
         in_heatwave = between(month_date, as.Date("2014-09-01"), as.Date("2016-06-01")))

tab <- table(monthly$in_heatwave, monthly$excluded)
fisher <- fisher.test(tab)
warm_model <- glm(excluded ~ anomaly + station, family = binomial,
                  data = filter(monthly, !is.na(anomaly)))
or_warm <- exp(c(coef(warm_model)[["anomaly"]],
                 confint.default(warm_model)["anomaly", ]))

flag_rates <- qc |>
  filter(!is.na(sst)) |>
  mutate(in_heatwave = between(date, as.Date("2014-09-01"), as.Date("2016-06-30"))) |>
  group_by(in_heatwave) |>
  summarise(flag_rate = mean(qc_aggregate %in% c(3, 4)), .groups = "drop")

missingness <- list(
  pct_excluded_heatwave = 100 * mean(monthly$excluded[monthly$in_heatwave]),
  pct_excluded_other    = 100 * mean(monthly$excluded[!monthly$in_heatwave]),
  fisher_p              = fisher$p.value,
  or_per_degree         = setNames(or_warm, c("estimate", "low", "high")),
  flag_rate_heatwave    = 100 * flag_rates$flag_rate[flag_rates$in_heatwave],
  flag_rate_other       = 100 * flag_rates$flag_rate[!flag_rates$in_heatwave]
)
saveRDS(missingness, "data/processed/missingness.rds")

# ---- Figure: one station, 2013 to 2017 ----
example_station <- "amphitrite_point_lightstation"
ex <- weekly |>
  filter(station == example_station,
         between(week, as.Date("2013-01-01"), as.Date("2017-12-31")))

p <- ggplot(ex, aes(week, anomaly)) +
  geom_rect(data = filter(ex, mhw),
            aes(xmin = week, xmax = week + 7, ymin = -Inf, ymax = Inf),
            inherit.aes = FALSE, fill = eb_accent(3), alpha = 0.6) +
  geom_hline(yintercept = 0, colour = eb_col$muted) +
  geom_line(colour = eb_col$ink, linewidth = 0.5) +
  geom_point(data = filter(ex, alarm), aes(week, anomaly),
             shape = 21, fill = eb_accent(1), colour = eb_col$ink, size = 2.6) +
  labs(title = "Amphitrite Point: weekly sea temperature anomaly, 2013 to 2017",
       subtitle = "Shaded: weeks with a marine heatwave day (Hobday definition). Points: CUSUM alarms.",
       x = NULL, y = "Anomaly (°C)") +
  theme_eb()
ggsave("figures/surveillance_example.png", p, width = 9, height = 4.5, dpi = 200)

# ---- Checks (paste this output) ----
print(stations, n = 20)
cat("Median days the first alarm came before the first heatwave day:",
    median(stations$days_alarm_before_mhw, na.rm = TRUE), "\n")
str(missingness)
