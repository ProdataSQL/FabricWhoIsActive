WHILE (1=1)
BEGIN
-- 1. Full scan
SELECT PaymentType, COUNT_BIG(*) AS Trips, SUM(TotalAmount) AS Revenue
FROM dbo.Trip GROUP BY ALL;

-- 2. Aggregation
SELECT PassengerCount, COUNT_BIG(*) AS Trips, AVG(TripDistanceMiles) AS AvgDistance
FROM dbo.Trip GROUP BY ALL;

-- 3. Join with Date
SELECT d.Year, d.Month, COUNT_BIG(*) AS Trips, SUM(t.TotalAmount) AS Revenue
FROM dbo.Trip t JOIN dbo.Date d ON t.DateID = d.DateID
GROUP BY ALL;

-- 4. Join with Time
SELECT tm.HourNumber, COUNT_BIG(*) AS Trips, AVG(t.FareAmount) AS AvgFare
FROM dbo.Trip t JOIN dbo.Time tm ON t.PickupTimeID = tm.TimeID
GROUP BY ALL;

-- 5. Join with Geography
SELECT g.City, COUNT_BIG(*) AS Trips, SUM(t.TotalAmount) AS Revenue
FROM dbo.Trip t JOIN dbo.Geography g ON t.PickupGeographyID = g.GeographyID
GROUP BY ALL;

-- 6. Join with Weather
SELECT w.AvgTemperatureFahrenheit, COUNT_BIG(*) AS Trips, AVG(t.TripDistanceMiles) AS AvgDistance
FROM dbo.Trip t JOIN dbo.Weather w ON t.DateID = w.DateID
GROUP BY ALL;

-- 7. Multiple joins
SELECT d.Year, g.City, COUNT_BIG(*) AS Trips, SUM(t.TotalAmount) AS Revenue
FROM dbo.Trip t JOIN dbo.Date d ON t.DateID = d.DateID
JOIN dbo.Geography g ON t.PickupGeographyID = g.GeographyID
GROUP BY ALL;

-- 8. Two geography joins
SELECT p.City AS PickupCity, q.City AS DropoffCity, COUNT_BIG(*) AS Trips
FROM dbo.Trip t JOIN dbo.Geography p ON t.PickupGeographyID = p.GeographyID
JOIN dbo.Geography q ON t.DropoffGeographyID = q.GeographyID
GROUP BY ALL;

-- 9. Join and aggregation
SELECT d.DayName, tm.HourNumber, COUNT_BIG(*) AS Trips, AVG(t.TotalAmount) AS AvgAmount
FROM dbo.Trip t JOIN dbo.Date d ON t.DateID = d.DateID
JOIN dbo.Time tm ON t.PickupTimeID = tm.TimeID
GROUP BY ALL;

-- 10. Window aggregation, compact output
SELECT PaymentType, COUNT_BIG(*) AS Trips,
       AVG(AVG(CAST(TotalAmount AS FLOAT))) OVER () AS OverallAvgAmount
FROM dbo.Trip GROUP BY ALL;
END