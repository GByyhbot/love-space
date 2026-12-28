package service

import (
	"context"
	"fmt"
	"math"
	"sort"

	"github.com/GByyhbot/love-space/backend-go/internal/model"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

// Same domain and transforms as app/exif_meta.py.
func gcj02(lat, lng float64) (float64, float64) {
	if lng < 72.004 || lng > 137.8347 || lat < 0.8293 || lat > 55.8271 {
		return lat, lng
	}
	const pi = math.Pi
	const ee = 0.00669342162296594323
	const a = 6378245.0
	x, y := lng-105, lat-35
	root := math.Sqrt(math.Abs(x))
	wave := (20*math.Sin(6*x*pi) + 20*math.Sin(2*x*pi)) * 2 / 3
	dlat := -100 + 2*x + 3*y + 0.2*y*y + 0.1*x*y + 0.2*root + wave
	dlat += (20*math.Sin(y*pi) + 40*math.Sin(y/3*pi)) * 2 / 3
	dlat += (160*math.Sin(y/12*pi) + 320*math.Sin(y*pi/30)) * 2 / 3
	dlng := 300 + x + 2*y + 0.1*x*x + 0.1*x*y + 0.1*root + wave
	dlng += (20*math.Sin(x*pi) + 40*math.Sin(x/3*pi)) * 2 / 3
	dlng += (150*math.Sin(x/12*pi) + 300*math.Sin(x/30*pi)) * 2 / 3
	rad := lat / 180 * pi
	sin := math.Sin(rad)
	magic := 1 - ee*sin*sin
	sqrt := math.Sqrt(magic)
	return lat + dlat*180/(a*(1-ee)/(magic*sqrt)*pi), lng + dlng*180/(a/sqrt*math.Cos(rad)*pi)
}

type photoCluster struct {
	ID    string          `json:"id"`
	Lat   model.JSONFloat `json:"lat"`
	Lng   model.JSONFloat `json:"lng"`
	Count int             `json:"count"`
	Cover string          `json:"cover_id"`
	IDs   []string        `json:"photo_ids"`
}

func (c photoCluster) distance(lat, lng float64) float64 {
	const rad = math.Pi / 180
	p, q := float64(c.Lat)*rad, lat*rad
	x, y := math.Sin((q-p)/2), math.Sin((lng-float64(c.Lng))*rad/2)
	return 2 * 6371000 * math.Asin(min(1, math.Sqrt(x*x+math.Cos(p)*math.Cos(q)*y*y)))
}

func mapTaken(p sortablePhoto) float64 {
	if !p.takenAt.Valid || p.takenAt.Float64 == 0 {
		return -1
	}
	return p.takenAt.Float64
}

// Match Python float floor division, including exact grid boundaries.
func gridIndex(v, cell float64) int {
	rem := math.Mod(v, cell)
	n := math.Round((v - rem) / cell)
	if rem < 0 {
		n--
	}
	return int(n)
}

func (s *Service) PhotoMap(ctx context.Context, user store.UserRow, album string, q map[string]float64) (any, error) {
	photos, err := s.photoCandidates(ctx, user, album)
	if err != nil {
		return nil, err
	}
	points := photos[:0]
	var bounds map[string]model.JSONFloat
	for _, p := range photos {
		if !p.item.HasGPS {
			continue
		}
		p.lat, p.lng = gcj02(p.lat, p.lng)
		if v, ok := q["min_lat"]; ok && p.lat < v {
			continue
		}
		if v, ok := q["max_lat"]; ok && p.lat > v {
			continue
		}
		if v, ok := q["min_lng"]; ok && p.lng < v {
			continue
		}
		if v, ok := q["max_lng"]; ok && p.lng > v {
			continue
		}
		lat, lng := model.JSONFloat(p.lat), model.JSONFloat(p.lng)
		if bounds == nil {
			bounds = map[string]model.JSONFloat{"min_lat": lat, "max_lat": lat, "min_lng": lng, "max_lng": lng}
		}
		bounds["min_lat"] = min(bounds["min_lat"], lat)
		bounds["max_lat"] = max(bounds["max_lat"], lat)
		bounds["min_lng"] = min(bounds["min_lng"], lng)
		bounds["max_lng"] = max(bounds["max_lng"], lng)
		points = append(points, p)
	}
	// The first member is the cover and the fixed anchor for near-point grouping.
	sort.Slice(points, func(i, j int) bool {
		a, b := points[i], points[j]
		if mapTaken(a) != mapTaken(b) {
			return mapTaken(a) > mapTaken(b)
		}
		if a.created != b.created {
			return a.created > b.created
		}
		return a.item.ID < b.item.ID
	})
	zoom := max(1, min(20, q["zoom"]))
	cell := 360 / math.Exp2(zoom) * 0.14
	clusters := make([]photoCluster, 0)
	grid := map[string]int{}
	for _, p := range points {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		idx := -1
		id := "p_" + p.item.ID
		if zoom >= 16 {
			for i := range clusters {
				if clusters[i].distance(p.lat, p.lng) <= 15 {
					idx = i
					break
				}
			}
		} else {
			id = fmt.Sprintf("g_%d_%d", gridIndex(p.lat, cell), gridIndex(p.lng, cell))
			if i, ok := grid[id]; ok {
				idx = i
			} else {
				grid[id] = len(clusters)
			}
		}
		if idx < 0 {
			idx = len(clusters)
			clusters = append(clusters, photoCluster{ID: id, Lat: model.JSONFloat(p.lat), Lng: model.JSONFloat(p.lng), Cover: p.item.ID})
		}
		c := &clusters[idx]
		c.IDs = append(c.IDs, p.item.ID)
		c.Count++
	}
	sort.Slice(clusters, func(i, j int) bool {
		a, b := clusters[i], clusters[j]
		if a.Count != b.Count {
			return a.Count > b.Count
		}
		return a.ID < b.ID
	})
	return map[string]any{"coord_sys": "gcj02", "total_with_gps": len(points), "bounds": bounds, "clusters": clusters}, nil
}
