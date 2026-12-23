class_name PoliceInterceptor
extends PoliceUnit
## Highway Patrol interceptor (heat 3+): the same driving model as the patrol
## car with stronger class figures (PoliceTuning.specs). The coordinator uses
## it for flanking on parallel streets and for cutting in ahead of the rider.

var flank_side := 1.0              ## +1 = right of the rider's direction, -1 = left
